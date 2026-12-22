import Foundation
import os

/// A question of `ssh` that only the user can answer.
nonisolated public struct SSHPrompt: Sendable, Equatable {
	public enum Kind: Sendable, Equatable {
		/// The server is not in `known_hosts`. `text` holds the fingerprint of its key.
		case hostKey
		case password
		case passphrase
		/// A one-time code, for instance. Never remembered.
		case other
	}

	public let kind: Kind
	/// The words of `ssh`.
	public let text: String

	public init(_ text: String) {
		self.text = text
		// What a server asks itself starts with "(user@host) ", so it cannot pose as ssh.
		if text.hasPrefix("The authenticity of host ") {
			kind = .hostKey
		} else if text.hasPrefix("Enter passphrase for ") || text.hasPrefix("Bad passphrase, try again for ") {
			kind = .passphrase
		} else if text.hasSuffix("'s password: ") && !text.hasPrefix("(")
			|| text.hasPrefix("(") && text.lowercased().hasSuffix(") password: ") {
			kind = .password
		} else {
			kind = .other
		}
	}

	/// What a remembered answer is filed under: the question itself, so a secret is only ever
	/// given to the same account, host or key. A password also needs the ports (see `SSHRoute`).
	/// nil is never remembered.
	var secretKey: String? {
		switch kind {
		case .password: return text
		case .passphrase:
			guard let start = text.range(of: " for ") else { return text }
			return "passphrase" + text[start.lowerBound...]
		case .hostKey, .other: return nil
		}
	}
}

nonisolated public struct SSHAnswer: Sendable {
	/// Ignored for a host key, where answering means trusting it.
	public var text: String
	public var remember: Bool

	public init(_ text: String = "", remember: Bool = false) {
		self.text = text
		self.remember = remember
	}
}

/// The accounts a sign-in passes: the jump hosts and the destination. A password question of
/// `ssh` names no port, so the ports of the route are part of what a password is filed under.
nonisolated struct SSHRoute: Equatable {
	struct Hop: Equatable {
		/// `user@host` as questions of `ssh` name it.
		let account: String
		let port: String
	}

	let hops: [Hop]

	/// nil when a password of this question cannot be told apart from another one.
	func key(_ question: String) -> String? {
		// One account on two ports asks the same question twice.
		guard Set(hops.map(\.account)).count == Set(hops.map { $0.account + ":" + $0.port }).count else { return nil }
		return "[" + hops.map { $0.account + ":" + $0.port }.joined(separator: " ") + "] " + question
	}

	/// Asks `ssh -G` how it reads its configuration, nil when it cannot tell (call off the main thread).
	static func resolve(_ executable: String, _ arguments: [String], environment: [String: String]) -> SSHRoute? {
		func settings(_ arguments: [String]) -> [String: String]? {
			guard let result = ToolProcess.run(executable, ["-G"] + arguments, environment: environment,
			                                   timeout: 5, limit: 1 << 20), result.status == 0 else { return nil }
			let lines = String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: \.isNewline)
			return Dictionary(lines.compactMap { line in
				line.firstIndex(of: " ").map { (String(line[..<$0]), String(line[line.index(after: $0)...])) }
			}) { first, _ in first }
		}
		func hop(_ settings: [String: String]) -> Hop? {
			guard let user = settings["user"], let host = settings["hostname"], let port = settings["port"] else { return nil }
			return Hop(account: user + "@" + host, port: port)
		}
		guard let destination = settings(arguments), let last = hop(destination) else { return nil }
		var hops: [Hop] = []
		let jumps = destination["proxyjump"].flatMap { $0 == "none" ? nil : $0.split(separator: ",") } ?? []
		for jump in jumps {
			let address = jump.hasPrefix("ssh://") ? String(jump) : "ssh://" + jump
			guard let resolved = settings(["--", address]).flatMap(hop) else { return nil }
			hops.append(resolved)
		}
		return SSHRoute(hops: hops + [last])
	}
}

/// Where an SSH Git address signs in.
nonisolated public struct SSHLogin: Equatable, Sendable {
	public let host: String
	public let user: String?
	public let port: Int?

	/// nil for an address that does not use SSH.
	public init?(gitAddress address: String) {
		if address.lowercased().hasPrefix("ssh://") {
			guard let parts = URLComponents(string: address), let host = parts.host else { return nil }
			self.host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
			user = parts.user
			port = parts.port
		} else {
			// scp-like: [user@]host:path
			guard !address.contains("://"), let colon = address.firstIndex(of: ":"), !address[..<colon].contains("/") else { return nil }
			var parts = address[..<colon].split(separator: "@", omittingEmptySubsequences: false).map(String.init)
			host = parts.removeLast()
			user = parts.isEmpty ? nil : parts.joined(separator: "@")
			port = nil
		}
		guard !host.isEmpty else { return nil }
	}

	/// No method of signing in, so nothing but the host key is ever asked. A connection shared
	/// by the configuration is not used, it would skip the check of the key.
	var arguments: [String] {
		let options = [
			"StrictHostKeyChecking=ask", "BatchMode=no", "PreferredAuthentications=none", "ControlMaster=no",
			"ControlPath=none", "ForkAfterAuthentication=no", "ForwardAgent=no", "ForwardX11=no",
			"PermitLocalCommand=no", "ClearAllForwardings=yes", "ConnectTimeout=15",
		]
		var arguments = ["-T"] + options.flatMap { ["-o", $0] }
		if let port { arguments += ["-p", String(port)] }
		if let user { arguments += ["-l", user] }
		return arguments + ["--", host, "true"]
	}
}

/// A tunnel to a database server through the system `ssh`: a Unix socket in a private folder,
/// forwarded to the server. `~/.ssh/config`, `known_hosts` and the agent apply. Questions of
/// `ssh` come through an askpass script and two named pipes, so no answer is ever in an
/// argument, the environment or a file.
nonisolated public final class SSHForward: Sendable {
	/// Questions and answers pass through the pipes. `read` and `printf` are shell builtins.
	private static let askpass = """
	#!/bin/sh
	[ "${SSH_ASKPASS_PROMPT-}" = none ] && exit 0
	d=${0%/*}
	printf '%s\\0' "$1" > "$d/prompt" || exit 1
	IFS= read -r answer < "$d/answer" || exit 1
	printf '%s\\n' "$answer"

	"""
	/// Runs `ssh` and ends it when the standard input closes, which also happens when the
	/// application crashes. The command comes as arguments of the script.
	fileprivate static let watchdog = """
	exec 3<&0
	"$@" 3<&- </dev/null &
	child=$!
	{ read -r _ <&3; kill "$child"; } 2>/dev/null &
	watcher=$!
	wait "$child"
	status=$?
	kill "$watcher" 2>/dev/null
	exit "$status"
	"""
	/// The time `ssh` has to answer, not counting the time of the user.
	private static let timeout = Duration.seconds(30)
	/// How long a closing connection has to say goodbye.
	private static let linger = 0.5

	public let socketPath: String
	/// The remembered answers by question, updated by this sign-in.
	public let secrets: [String: String]
	private let ssh: SSHProcess

	private init(socketPath: String, secrets: [String: String], ssh: SSHProcess) {
		self.socketPath = socketPath
		self.secrets = secrets
		self.ssh = ssh
	}

	deinit { ssh.stop(after: Self.linger) }

	public var isRunning: Bool { ssh.process.isRunning }

	public func close() { ssh.stop(after: Self.linger) }

	/// Why the last forwarded connection could not reach the server, in the words of `ssh`.
	public var channelFailure: String? {
		ssh.errors.split(separator: "\n").last { $0.contains("open failed") }.map(String.init)
	}

	static func arguments(_ tunnel: DatabaseConnection.SSHTunnel, socket: String, host: String, port: Int) throws -> [String] {
		let host = host.trimmingCharacters(in: .whitespaces)
		guard !host.isEmpty, !host.contains(where: { $0.isWhitespace || "/[]".contains($0) }), (1...65535).contains(port) else {
			throw DatabaseError(Strings.database.connectionFailed(reason: host))
		}
		let options = [
			// A forward of the configuration may find its port taken. The tunnel works without it.
			"ExitOnForwardFailure=no", "StrictHostKeyChecking=ask", "BatchMode=no", "NumberOfPasswordPrompts=3",
			// A tunnel of its own, which ends with this process.
			"ControlMaster=no", "ControlPath=none", "ForkAfterAuthentication=no",
			"ForwardAgent=no", "ForwardX11=no", "PermitLocalCommand=no",
			"ConnectTimeout=15", "ServerAliveInterval=15", "ServerAliveCountMax=3", "StreamLocalBindMask=0177",
		]
		var arguments = ["-N", "-T"] + options.flatMap { ["-o", $0] }
		arguments += ["-L", socket + ":" + (host.contains(":") ? "[\(host)]" : host) + ":\(port)"]
		arguments += identity(tunnel)
		return arguments + ["--", tunnel.host.trimmingCharacters(in: .whitespaces)]
	}

	/// The arguments of a shared connection that other `ssh` commands share through `socket`
	/// (`-S`). It runs no command and ends with this process. `keepAlive` seconds between
	/// messages of an idle connection, 0 for none.
	static func sharedArguments(_ tunnel: DatabaseConnection.SSHTunnel, socket: String, keepAlive: Int) throws -> [String] {
		let host = tunnel.host.trimmingCharacters(in: .whitespaces)
		guard !host.isEmpty, !host.contains(where: { $0.isWhitespace || "/[]".contains($0) }),
		      (0...3600).contains(keepAlive) else {
			throw DatabaseError(Strings.database.connectionFailed(reason: host))
		}
		var options = [
			"StrictHostKeyChecking=ask", "BatchMode=no", "NumberOfPasswordPrompts=3", "ControlPersist=no",
			"ForkAfterAuthentication=no", "ForwardAgent=no", "ForwardX11=no", "PermitLocalCommand=no",
			"ClearAllForwardings=yes", "ConnectTimeout=15",
		]
		if keepAlive > 0 { options += ["ServerAliveInterval=\(keepAlive)", "ServerAliveCountMax=3", "TCPKeepAlive=yes"] }
		var arguments = ["-N", "-T", "-M", "-S", socket] + options.flatMap { ["-o", $0] }
		arguments += identity(tunnel)
		return arguments + ["--", host]
	}

	/// The port, key and user of a login.
	static func identity(_ tunnel: DatabaseConnection.SSHTunnel) -> [String] {
		var arguments: [String] = []
		if let port = tunnel.port { arguments += ["-p", String(port)] }
		let key = tunnel.keyFile.trimmingCharacters(in: .whitespaces)
		if !key.isEmpty { arguments += ["-i", (key as NSString).expandingTildeInPath] }
		let user = tunnel.user.trimmingCharacters(in: .whitespaces)
		if !user.isEmpty { arguments += ["-l", user] }
		return arguments
	}

	/// Opens a shared connection and waits until it has signed in. Its `socketPath` is the `-S`
	/// of the commands that share it. `ask` returning nil gives up with a `CancellationError`.
	public static func openShared(_ tunnel: DatabaseConnection.SSHTunnel, keepAlive: Int,
	                              environment: [String: String], secrets: [String: String] = [:],
	                              executable: String = "/usr/bin/ssh",
	                              ask: @Sendable (SSHPrompt) async -> SSHAnswer?) async throws -> SSHForward {
		try await start(executable, environment: environment, secrets: secrets, ask: ask) {
			try sharedArguments(tunnel, socket: $0, keepAlive: keepAlive)
		}
	}

	/// Starts `ssh` and waits until the socket accepts connections. `ask` returning nil gives up
	/// with a `CancellationError`.
	public static func open(_ tunnel: DatabaseConnection.SSHTunnel, host: String, port: Int,
	                        environment: [String: String], secrets: [String: String] = [:],
	                        executable: String = "/usr/bin/ssh",
	                        ask: @Sendable (SSHPrompt) async -> SSHAnswer?) async throws -> SSHForward {
		try await start(executable, environment: environment, secrets: secrets, ask: ask) {
			try arguments(tunnel, socket: $0, host: host, port: port)
		}
	}

	/// Lets the user add the unknown host key of an SSH login to `known_hosts`: `ssh` asks its own
	/// question, writes the key once it is confirmed and leaves without signing in. False when the
	/// user declined or `ssh` asked nothing about a key (a changed key is never offered).
	public static func trustHost(_ login: SSHLogin, environment: [String: String], cancel: CancelToken,
	                             executable: String = "/usr/bin/ssh",
	                             ask: @Sendable (SSHPrompt) async -> Bool) async throws -> Bool {
		let folder = try privateFolder()
		let ssh = SSHProcess(folder: folder)
		defer { ssh.stop(after: 0) }
		let (prompts, answers, environment) = try questions(in: folder, environment)
		try ssh.start(executable, login.arguments, environment)
		var trusted = false
		var deadline = ContinuousClock.now + timeout
		while true {
			// Read before the prompt: `ssh` may have ended right after asking.
			let running = ssh.process.isRunning
			if cancel.isCancelled { return false }
			if let text = prompts.next() {
				let prompt = SSHPrompt(text)
				// Nothing else is answered, a password least of all.
				guard prompt.kind == .hostKey, await ask(prompt), !cancel.isCancelled else {
					return trusted
				}
				answers.write("yes\n")
				trusted = true
				deadline = .now + timeout
			} else if !running {
				return trusted
			} else if ContinuousClock.now > deadline {
				return trusted
			}
			try await Task.sleep(for: .milliseconds(50))
		}
	}

	private static func start(_ executable: String, environment: [String: String], secrets: [String: String],
	                          ask: @Sendable (SSHPrompt) async -> SSHAnswer?,
	                          build: (String) throws -> [String]) async throws -> SSHForward {
		let folder = try privateFolder()
		let socket = folder + "/s"
		let ssh = SSHProcess(folder: folder)
		do {
			let (prompts, answers, environment) = try questions(in: folder, environment)
			let arguments = try build(socket)
			try ssh.start(executable, arguments, environment)
			// Resolved at the first password question.
			var route: SSHRoute??

			var secrets = secrets
			var fresh: [String: String] = [:]
			var asked: Set<String> = []
			var deadline = ContinuousClock.now + timeout
			while !FileManager.default.fileExists(atPath: socket) {
				try Task.checkCancellation()
				if let text = prompts.next() {
					let prompt = SSHPrompt(text)
					var key = prompt.secretKey
					if prompt.kind == .password {
						if route == nil {
							route = await Task.detached { SSHRoute.resolve(executable, arguments, environment: environment) }.value
						}
						key = route.flatMap { $0 }.flatMap { route in key.flatMap(route.key) }
					}
					let answer: String
					if let key, !asked.contains(key), let saved = secrets[key] {
						asked.insert(key)
						answer = saved
					} else {
						// Asked again: the remembered answer was wrong.
						if let key {
							secrets[key] = nil
							fresh[key] = nil
							asked.insert(key)
						}
						guard let given = await ask(prompt) else { throw CancellationError() }
						answer = prompt.kind == .hostKey ? "yes" : given.text
						if let key, given.remember { fresh[key] = answer }
					}
					answers.write(answer + "\n")
					deadline = .now + timeout
				} else if !ssh.process.isRunning || ssh.cannotListen(on: socket) {
					throw ssh.failure()
				} else if ContinuousClock.now > deadline {
					throw DatabaseError(Strings.database.connectionTimedOut)
				}
				try await Task.sleep(for: .milliseconds(50))
			}
			// The socket appears just before it listens.
			try await Task.sleep(for: .milliseconds(50))
			return SSHForward(socketPath: socket, secrets: secrets.merging(fresh) { $1 }, ssh: ssh)
		} catch {
			ssh.stop(after: 0)
			throw error
		}
	}

	/// Puts the askpass script and its two pipes into `folder`, and names the script in the
	/// environment for `ssh`.
	private static func questions(in folder: String, _ environment: [String: String]) throws
		-> (prompts: Pipe, answers: Pipe, environment: [String: String]) {
		let script = folder + "/askpass"
		try Data(askpass.utf8).write(to: URL(fileURLWithPath: script))
		guard chmod(script, 0o700) == 0 else { throw posixError() }
		let settings = ["SSH_ASKPASS": script, "SSH_ASKPASS_REQUIRE": "force"]
		return (try Pipe(folder + "/prompt"), try Pipe(folder + "/answer"), environment.merging(settings) { $1 })
	}

	/// A folder only this user can enter. Its path is short enough for a socket.
	private static func privateFolder() throws -> String {
		guard let path = TemporaryFiles.makeFolder() else { throw posixError() }
		return path
	}

	private static func posixError() -> DatabaseError {
		DatabaseError(Strings.database.tunnelFailed(reason: String(cString: strerror(errno))))
	}

	/// A named pipe held open at both ends, so neither side blocks in opening it.
	private final class Pipe {
		private let descriptor: Int32
		private var buffer: [UInt8] = []

		init(_ path: String) throws {
			guard mkfifo(path, 0o600) == 0 else { throw SSHForward.posixError() }
			descriptor = Darwin.open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
			guard descriptor >= 0 else { throw SSHForward.posixError() }
		}

		deinit { Darwin.close(descriptor) }

		/// The next message ending with a zero byte, if it has arrived.
		func next() -> String? {
			var chunk = [UInt8](repeating: 0, count: 4096)
			while buffer.count < 1 << 16 {
				let count = Darwin.read(descriptor, &chunk, chunk.count)
				guard count > 0 else { break }
				buffer += chunk[0..<count]
			}
			guard let end = buffer.firstIndex(of: 0) else { return nil }
			defer { buffer.removeSubrange(...end) }
			return String(decoding: buffer[..<end], as: UTF8.self)
		}

		func write(_ text: String) {
			_ = Array(text.utf8).withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
		}
	}
}

/// The running `ssh` with its folder and what it wrote to the error output.
nonisolated private final class SSHProcess: @unchecked Sendable {
	/// The shell watching `ssh`. Only started and asked about, from any thread.
	let process = Process()
	/// Closing its writing end stops `ssh`.
	private let input = Foundation.Pipe()
	private let stopped = OSAllocatedUnfairLock(initialState: false)
	private let folder: String
	private let output = OSAllocatedUnfairLock(initialState: Data())
	private let ended = DispatchSemaphore(value: 0)

	init(folder: String) { self.folder = folder }

	/// The last part of the error output.
	var errors: String { String(decoding: output.withLock { $0 }, as: UTF8.self) }

	func start(_ executable: String, _ arguments: [String], _ environment: [String: String]) throws {
		process.executableURL = URL(fileURLWithPath: "/bin/sh")
		process.arguments = ["-c", SSHForward.watchdog, "ssh-watch", executable] + arguments
		process.environment = environment
		// A shell of the terminal must not keep the tunnel alive.
		_ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
		process.standardInput = input
		process.standardOutput = FileHandle.nullDevice
		let pipe = Foundation.Pipe()
		process.standardError = pipe
		try process.run()
		let output = output
		let ended = ended
		// A thread of its own: a helper left running may keep the pipe open.
		Thread.detachNewThread {
			while true {
				let data = pipe.fileHandleForReading.availableData
				if data.isEmpty { break }
				output.withLock { $0 = Data(($0 + data).suffix(8192)) }
			}
			ended.signal()
		}
	}

	/// `ssh` goes on when a forward fails, so a failure of the socket has to be noticed.
	func cannotListen(on socket: String) -> Bool {
		errors.split(whereSeparator: \.isNewline).contains { $0.contains("unix_listener") && $0.contains(socket) }
	}

	/// Why `ssh` failed.
	func failure() -> DatabaseError {
		_ = ended.wait(timeout: .now() + 1)
		let text = errors
		if text.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") {
			return DatabaseError(Strings.database.hostKeyChanged)
		}
		let lines = text.split(whereSeparator: \.isNewline).suffix(3).joined(separator: "\n")
		if !lines.isEmpty { return DatabaseError(Strings.database.tunnelFailed(reason: lines)) }
		let status = process.isRunning ? "" : String(process.terminationStatus)
		return DatabaseError(Strings.database.tunnelFailed(reason: status))
	}

	/// Ends `ssh` and removes the folder. Closing the pipes ends a waiting askpass.
	func stop(after delay: TimeInterval) {
		let end: @Sendable () -> Void = { [self] in
			let first = stopped.withLock { done in
				defer { done = true }
				return !done
			}
			guard first else { return }
			try? input.fileHandleForWriting.close()
			try? FileManager.default.removeItem(atPath: folder)
		}
		if delay > 0 { DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: end) } else { end() }
	}
}
