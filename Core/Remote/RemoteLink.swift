import Foundation

/// A signed-in `ssh` connection of a saved server that later commands share (`ssh -S`), so
/// the sign-in, the host key question and the keep-alive happen once. The connection ends with
/// this object or with `close()`.
nonisolated public final class RemoteLink: Sendable {
	public let server: RemoteServer
	private let forward: SSHForward
	private let tunnel: DatabaseConnection.SSHTunnel
	private let environment: [String: String]
	private let executable: String

	private init(server: RemoteServer, forward: SSHForward, tunnel: DatabaseConnection.SSHTunnel,
	             environment: [String: String], executable: String) {
		self.executable = executable
		self.server = server
		self.forward = forward
		self.tunnel = tunnel
		self.environment = environment
	}

	public var isRunning: Bool { forward.isRunning }

	/// The socket other `ssh` commands share this connection through (`-S`).
	public var socketPath: String { forward.socketPath }

	/// The remembered answers of the sign-in, updated by it.
	public var secrets: [String: String] { forward.secrets }

	public func close() { forward.close() }

	/// The login of a server as a tunnel describes it.
	public static func login(_ server: RemoteServer) -> DatabaseConnection.SSHTunnel {
		DatabaseConnection.SSHTunnel(host: server.host, port: server.port, user: server.user,
		                             keyFile: server.authentication == .key ? server.keyFile : "")
	}

	/// Signs in to `server`, which must be an SSH server or an SFTP one with its own host (see
	/// `RemoteServer.endpoint`). `ask` returning nil gives up with a `CancellationError`.
	public static func open(_ server: RemoteServer, environment: [String: String], secrets: [String: String] = [:],
	                        executable: String = "/usr/bin/ssh",
	                        ask: @Sendable (SSHPrompt) async -> SSHAnswer?) async throws -> RemoteLink {
		let tunnel = login(server)
		let forward = try await SSHForward.openShared(tunnel, keepAlive: server.effectiveKeepAlive, environment: environment,
		                                              secrets: secrets, executable: executable, ask: ask)
		return RemoteLink(server: server, forward: forward, tunnel: tunnel, environment: environment, executable: executable)
	}

	/// The arguments of `ssh` running `command` through the shared connection.
	func arguments(_ command: String) -> [String] {
		["-S", forward.socketPath, "-o", "ControlMaster=no", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15",
		 "-T"] + SSHForward.identity(tunnel)
			// Always a POSIX shell, whatever the login shell of the account is (fish, for one).
			+ ["--", tunnel.host.trimmingCharacters(in: .whitespaces), "exec sh -c " + Self.quote(command)]
	}

	/// Runs `command` on the server (a shell command line, see `quote`). nil when `ssh` could not
	/// run, ran out of time or wrote more than `limit` bytes.
	public func run(_ command: String, input: Data? = nil, timeout: TimeInterval = 30,
	                limit: Int = 64 << 20) async -> ToolProcess.Output? {
		let arguments = arguments(command), environment = environment, executable = executable
		return await Task.detached {
			ToolProcess.run(executable, arguments, environment: environment, input: input, timeout: timeout, limit: limit)
		}.value
	}

	/// An entry of a folder on the server.
	public struct Entry: Sendable, Equatable {
		public let name: String
		public let isFolder: Bool
	}

	/// The entries of a folder (a link to a folder counts as one), folders first. nil when it cannot be read.
	/// Names end with a zero byte, so any name is told apart.
	public func list(_ folder: String) async -> [Entry]? {
		let find = "find -L . -mindepth 1 -maxdepth 1"
		let command = "cd -- \(Self.word(folder)) && { \(find) -type d -exec printf 'd%s\\0' {} + ; "
			+ "\(find) ! -type d -exec printf 'f%s\\0' {} + ; }"
		guard let output = await run(command, limit: 8 << 20), output.status == 0 else { return nil }
		return Self.entries(output.stdout)
	}

	/// Reads a listing of `d` or `f` and `./name`, each ended by a zero byte.
	static func entries(_ listing: Data) -> [Entry] {
		let found = listing.split(separator: 0).compactMap { item -> Entry? in
			var name = String(decoding: item.dropFirst(), as: UTF8.self)
			if name.hasPrefix("./") { name.removeFirst(2) }
			return name.isEmpty ? nil : Entry(name: name, isFolder: item.first == UInt8(ascii: "d"))
		}
		return found.sorted {
			$0.isFolder != $1.isFolder ? $0.isFolder : $0.name.localizedStandardCompare($1.name) == .orderedAscending
		}
	}

	/// What reading a file gave.
	public enum Reading: Sendable, Equatable {
		case content(Data)
		case missing
		/// Also a file larger than the limit.
		case failed
	}

	/// Tells the state a command found on the server from failures of the command and of `ssh`.
	private static let differs: Int32 = 9

	public func read(_ path: String, limit: Int = 16 << 20) async -> Reading {
		let file = Self.word(path)
		guard let output = await run("[ -e \(file) ] || exit \(Self.differs); cat -- \(file)", timeout: 60, limit: limit) else { return .failed }
		return output.status == 0 ? .content(output.stdout) : output.status == Self.differs ? .missing : .failed
	}

	public enum Writing: Sendable, Equatable {
		case written
		/// The file is not what the caller expected. Nothing was written.
		case changed
		/// With the last words of the server.
		case failed(String)
	}

	/// Writes a file on the server, only while its content is still `expected` (nil: while there is
	/// no such file, its folder is made too). The data goes to a private temporary file of the server
	/// first and is checked there, so a broken transfer leaves the file as it was. The file is
	/// written in place, so it keeps its owner, permissions and links to it.
	public func write(_ path: String, _ data: Data, expecting expected: Data?) async -> Writing {
		let command = await Task.detached { Self.writeCommand(path, data, expecting: expected) }.value
		guard let output = await run(command, input: data, timeout: 300) else { return .failed("") }
		switch output.status {
		case 0: return .written
		case Self.differs: return .changed
		default:
			let words = String(decoding: output.stderr, as: UTF8.self).split(whereSeparator: \.isNewline).suffix(2)
			return .failed(words.joined(separator: "\n"))
		}
	}

	/// The comparison and the write are one command, so hardly any time is left for a change in between.
	static func writeCommand(_ path: String, _ data: Data, expecting expected: Data?) -> String {
		// A missing file has the sum " ", as `sum` prints it.
		let old = expected.map(PosixChecksum.sum) ?? " ", new = PosixChecksum.sum(data)
		let check = expected == nil
			? "[ ! -e \"$f\" ] && [ ! -L \"$f\" ] || exit \(differs); mkdir -p -- \"$(dirname -- \"$f\")\" || exit 1"
			: "[ -f \"$f\" ] && [ \"$(sum \"$f\")\" = '\(old)' ] || exit \(differs)"
		return """
		sum() { set -- $(cksum 2>/dev/null < "$1"); echo "$1 $2"; }
		f=\(word(path))
		t=$(mktemp) || exit 1
		trap 'rm -f "$t"' EXIT
		trap 'exit 1' HUP INT TERM
		cat > "$t" && [ "$(sum "$t")" = '\(new)' ] || exit 1
		\(check)
		cat "$t" > "$f" && [ "$(sum "$f")" = '\(new)' ] && exit 0
		[ "$(sum "$f" 2>/dev/null)" = '\(old)' ] && exit 1
		trap - EXIT
		echo "$t" >&2
		exit 1
		"""
	}

	/// The remote shell of `rsync` (`-e`): through the open connection when there is a socket,
	/// else a login of its own.
	public static func rsyncShell(_ server: RemoteServer, socket: String?) -> String {
		func word(_ text: String) -> String { text.contains(where: { $0.isWhitespace || "\"'\\".contains($0) }) ? "\"" + text.replacingOccurrences(of: "\"", with: "\\\"") + "\"" : text }
		if let socket { return (["ssh", "-S", socket, "-o", "ControlMaster=no"]).map(word).joined(separator: " ") }
		var arguments = ["ssh"]
		if server.effectiveKeepAlive > 0 { arguments += ["-o", "ServerAliveInterval=\(server.effectiveKeepAlive)"] }
		arguments += SSHForward.identity(Self.login(server))
		return arguments.map(word).joined(separator: " ")
	}

	/// `user@host:path` for `rsync`, the path escaped for the remote shell.
	public static func rsyncTarget(_ login: RemoteServer, path: String) -> String {
		let user = login.user.trimmingCharacters(in: .whitespaces)
		let host = login.host.trimmingCharacters(in: .whitespaces)
		let safe = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_./-@%+=:,~")
		let escaped = String(path.flatMap { safe.contains($0) ? [$0] : ["\\", $0] })
		return (user.isEmpty ? "" : user + "@") + (host.contains(":") ? "[\(host)]" : host) + ":" + escaped
	}

	/// The arguments of `ssh` for an interactive shell on the server in its folder, for a
	/// terminal. The terminal answers the questions of `ssh` itself.
	public static func terminalArguments(_ server: RemoteServer) -> [String] {
		var arguments = ["-t"]
		if server.effectiveKeepAlive > 0 {
			arguments += ["-o", "ServerAliveInterval=\(server.effectiveKeepAlive)", "-o", "ServerAliveCountMax=3"]
		}
		arguments += SSHForward.identity(login(server))
		let folder = server.remotePath.trimmingCharacters(in: .whitespaces)
		// A folder that is not there leaves the shell in the login folder, with the message of `cd`.
		let command = (folder.isEmpty ? "" : "cd -- \(word(folder)); ") + "exec \"${SHELL:-/bin/sh}\" -l"
		return arguments + ["--", server.host.trimmingCharacters(in: .whitespaces), "exec sh -c " + quote(command)]
	}

	/// A folder of the server as one word of a shell command line, `~` still meaning the home folder.
	public static func word(_ path: String) -> String {
		if path == "~" { return "\"$HOME\"" }
		if path.hasPrefix("~/") { return "\"$HOME\"/" + quote(String(path.dropFirst(2))) }
		return quote(path)
	}

	/// `text` as one word of a shell command line.
	public static func quote(_ text: String) -> String {
		"'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
	}
}
