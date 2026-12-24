import Foundation
import Network
import os
import XCTest
@testable import MinorIDE

final class SSHPromptTests: XCTestCase {
	func testTellsQuestionsApart() {
		XCTAssertEqual(SSHPrompt("The authenticity of host 'a (1.2.3.4)' can't be established.").kind, .hostKey)
		XCTAssertEqual(SSHPrompt("Enter passphrase for key '/k': ").kind, .passphrase)
		XCTAssertEqual(SSHPrompt("me@host's password: ").kind, .password)
		XCTAssertEqual(SSHPrompt("(me@host) Password: ").kind, .password)
		// Questions of a server cannot pose as those of ssh.
		XCTAssertEqual(SSHPrompt("(me@host) The authenticity of host 'a' (yes/no)? ").kind, .other)
		XCTAssertEqual(SSHPrompt("(me@host) Enter passphrase for key '/k': ").kind, .other)
		XCTAssertNil(SSHPrompt("(me@host) Verification code: ").secretKey)
		XCTAssertEqual(SSHPrompt("Bad passphrase, try again for key '/k': ").secretKey,
		               SSHPrompt("Enter passphrase for key '/k': ").secretKey)
		XCTAssertNotEqual(SSHPrompt("me@jump's password: ").secretKey, SSHPrompt("me@host's password: ").secretKey)
	}

	func testFilesPasswordsUnderThePortsOfTheRoute() {
		let jump = SSHRoute.Hop(account: "me@jump", port: "22")
		let route = SSHRoute(hops: [jump, .init(account: "me@db", port: "2222")])
		XCTAssertEqual(route.key("q"), "[me@jump:22 me@db:2222] q")
		XCTAssertNil(SSHRoute(hops: [jump, .init(account: "me@jump", port: "23")]).key("q"))
	}

	func testReadsTheLoginOfAGitAddress() {
		let ssh = SSHLogin(gitAddress: "ssh://git@example.invalid:2222/team/app.git")
		XCTAssertEqual([ssh?.host, ssh?.user], ["example.invalid", "git"])
		XCTAssertEqual(ssh?.port, 2222)
		XCTAssertEqual(SSHLogin(gitAddress: "work:team/app.git")?.host, "work")
		XCTAssertNil(SSHLogin(gitAddress: "https://example.invalid/app.git"))
	}

	func testBuildsArguments() throws {
		let tunnel = DatabaseConnection.SSHTunnel(host: "-oProxyCommand=x", user: "me")
		let arguments = try SSHForward.arguments(tunnel, socket: "/tmp/s", host: "::1", port: 5432)
		XCTAssertEqual(Array(arguments.suffix(2)), ["--", "-oProxyCommand=x"])
		XCTAssertTrue(arguments.contains("/tmp/s:[::1]:5432"))
		XCTAssertFalse(arguments.contains("-p"))
		let other = DatabaseConnection.SSHTunnel(host: "h", port: 2222)
		XCTAssertTrue(try SSHForward.arguments(other, socket: "/tmp/s", host: "db", port: 1).joined(separator: " ").contains("-p 2222"))
		XCTAssertThrowsError(try SSHForward.arguments(tunnel, socket: "/tmp/s", host: "/var/run/x", port: 1))
	}

	func testBuildsSharedAndTerminalArguments() throws {
		let tunnel = DatabaseConnection.SSHTunnel(host: "h", port: 2200, user: "me", keyFile: "/k")
		let link = try SSHForward.sharedArguments(tunnel, socket: "/tmp/s", keepAlive: 20).joined(separator: " ")
		XCTAssertTrue(link.contains("-M -S /tmp/s"))
		XCTAssertTrue(link.contains("ServerAliveInterval=20"))
		XCTAssertTrue(link.contains("-p 2200 -i /k -l me -- h"))
		XCTAssertFalse(try SSHForward.sharedArguments(tunnel, socket: "/tmp/s", keepAlive: 0).joined().contains("ServerAlive"))
		XCTAssertThrowsError(try SSHForward.sharedArguments(.init(host: "a b"), socket: "/tmp/s", keepAlive: 5))
		XCTAssertThrowsError(try SSHForward.sharedArguments(tunnel, socket: "/tmp/s", keepAlive: -1))

		let listing = RemoteLink.entries(Data("fb.txt\0dZ\0da\0f\0".utf8))
		XCTAssertEqual(listing.map(\.name), ["a", "Z", "b.txt"])
		let rsyncServer = RemoteServer(name: "x", kind: .ssh, host: "h", user: "me", keyFile: "/my keys/k", keepAlive: 9)
		XCTAssertEqual(RemoteLink.rsyncTarget(rsyncServer, path: "/var/www/my site/"), "me@h:/var/www/my\\ site/")
		XCTAssertEqual(RemoteLink.rsyncShell(rsyncServer, socket: nil), "ssh -o ServerAliveInterval=9 -i \"/my keys/k\" -l me")
		XCTAssertEqual(RemoteLink.rsyncShell(rsyncServer, socket: "/tmp/s"), "ssh -S /tmp/s -o ControlMaster=no")
		XCTAssertEqual(RemoteServer(name: "x", localFolder: "src").localFolderURL(in: URL(fileURLWithPath: "/p")).path, "/p/src")
		XCTAssertEqual(RemoteServer(name: "x").localFolderURL(in: URL(fileURLWithPath: "/p")).path, "/p")

		let server = RemoteServer(name: "x", kind: .ssh, host: "h", remotePath: "~/it's here", keepAlive: 0)
		let terminal = RemoteLink.terminalArguments(server)
		XCTAssertFalse(terminal.joined().contains("ServerAlive"))
		XCTAssertEqual(terminal.last, "exec sh -c " + RemoteLink.quote("cd -- \"$HOME\"/'it'\\''s here'; exec \"${SHELL:-/bin/sh}\" -l"))
	}
}

/// Against an `sshd` of this user on a loopback port, with keys and `known_hosts` of its own.
final class SSHForwardTests: XCTestCase {
	private var folder = FileManager.default.temporaryDirectory.appendingPathComponent("sshd-" + UUID().uuidString)
	private var server = Process()
	private var wrapper = ""
	private var listener: NWListener?

	/// What the test answers, and what it was asked.
	private final class User: Sendable {
		let asked = OSAllocatedUnfairLock<[SSHPrompt.Kind]>(initialState: [])
		let passphrase: String?
		/// Answers every further question the same way.
		let repeats: Bool
		init(_ passphrase: String?, repeats: Bool = false) {
			self.passphrase = passphrase
			self.repeats = repeats
		}

		func answer(_ prompt: SSHPrompt) -> SSHAnswer? {
			let earlier = asked.withLock { list in
				defer { list.append(prompt.kind) }
				return list.filter { $0 == prompt.kind }.count
			}
			if prompt.kind == .hostKey { return SSHAnswer() }
			return earlier == 0 || repeats && earlier < 4 ? passphrase.map { SSHAnswer($0, remember: true) } : nil
		}
	}

	/// Skips before anything starts when the test needs a server that is not configured.
	private static let configured = [("testSignsInWithAPassword", ["MINORIDE_SSH"]),
	                                 ("testDatabasesThroughTheTunnel", ["MINORIDE_MYSQL", "MINORIDE_POSTGRES"])]

	override func setUpWithError() throws {
		let environment = ProcessInfo.processInfo.environment
		for (test, names) in Self.configured where name.contains(test) {
			try XCTSkipUnless(names.contains { environment[$0] != nil }, "No server configured")
		}
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
		                                        attributes: [.posixPermissions: 0o700])
		try keygen("host", passphrase: "")
		try keygen("client", passphrase: "open sesame")
		let port = Int.random(in: 20_000..<60_000)
		let path = folder.path
		try write("sshd_config", """
		Port \(port)
		ListenAddress 127.0.0.1
		HostKey \(path)/host
		AuthorizedKeysFile \(path)/client.pub
		PasswordAuthentication no
		KbdInteractiveAuthentication no
		UsePAM no
		StrictModes no
		PidFile none
		""")
		try write("ssh_config", """
		Port \(port)
		UserKnownHostsFile \(path)/known_hosts
		GlobalKnownHostsFile /dev/null
		IdentityAgent none
		IdentitiesOnly yes
		""")
		try write("ssh", "#!/bin/sh\nexec /usr/bin/ssh -F '\(path)/ssh_config' \"$@\"\n")
		wrapper = path + "/ssh"
		chmod(wrapper, 0o700)
		server.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
		server.arguments = ["-D", "-e", "-f", path + "/sshd_config"]
		// Its log tells when it listens. A trial connection would count as an attack and block the next ones.
		let log = folder.appendingPathComponent("log")
		try Data().write(to: log)
		server.standardError = try FileHandle(forWritingTo: log)
		try server.run()
		for _ in 0..<500 where server.isRunning {
			if try String(contentsOf: log, encoding: .utf8).contains("Server listening") { break }
			usleep(10_000)
		}
		try XCTSkipUnless(server.isRunning, "sshd does not start")
	}

	override func tearDown() {
		listener?.cancel()
		if server.isRunning { server.terminate() }
		try? FileManager.default.removeItem(at: folder)
	}

	/// Waits up to five seconds.
	private func wait(until condition: () -> Bool) async throws {
		for _ in 0..<50 where !condition() { try await Task.sleep(for: .milliseconds(100)) }
	}

	private func write(_ name: String, _ text: String) throws {
		try Data((text + "\n").utf8).write(to: folder.appendingPathComponent(name))
	}

	private func keygen(_ name: String, passphrase: String) throws {
		let result = ToolProcess.run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", passphrase,
		                                                     "-f", folder.appendingPathComponent(name).path],
		                             environment: [:], timeout: 10)
		XCTAssertEqual(result?.status, 0)
	}

	/// A server greeting everyone with "hello".
	private func greeter() async throws -> Int {
		let listener = try NWListener(using: .tcp, on: .any)
		self.listener = listener
		listener.newConnectionHandler = { connection in
			connection.start(queue: .global())
			connection.send(content: Data("hello".utf8), completion: .idempotent)
		}
		await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
			listener.stateUpdateHandler = { state in
				guard case .ready = state else { return }
				listener.stateUpdateHandler = nil
				continuation.resume()
			}
			listener.start(queue: .global())
		}
		return Int(listener.port?.rawValue ?? 0)
	}

	private func open(_ user: User, port: Int, secrets: [String: String] = [:]) async throws -> SSHForward {
		let tunnel = DatabaseConnection.SSHTunnel(host: "127.0.0.1", keyFile: folder.appendingPathComponent("client").path)
		return try await SSHForward.open(tunnel, host: "127.0.0.1", port: port, environment: [:], secrets: secrets,
		                                 executable: wrapper) { user.answer($0) }
	}

	func testForwardsAfterTrustAndPassphrase() async throws {
		let port = try await greeter()
		let first = User("open sesame")
		let tunnel = try await open(first, port: port)
		XCTAssertEqual(first.asked.withLock { $0 }, [.hostKey, .passphrase])
		XCTAssertEqual(Array(tunnel.secrets.values), ["open sesame"])
		let options = ServerOptions(host: "127.0.0.1", port: port, user: "", socket: tunnel.socketPath)
		let socket = try await ServerSocket.connect(options, .tcp)
		let greeting = try await socket.read(5)
		XCTAssertEqual(String(decoding: greeting, as: UTF8.self), "hello")
		socket.cancel()
		XCTAssertTrue(isProcessRunning(tunnel.socketPath))
		tunnel.close()
		try await wait { !isProcessRunning(tunnel.socketPath) }
		XCTAssertFalse(isProcessRunning(tunnel.socketPath))

		// The key is known and the passphrase remembered.
		let second = User(nil)
		let again = try await open(second, port: port, secrets: tunnel.secrets)
		XCTAssertEqual(second.asked.withLock { $0 }, [])
		again.close()

		// A wrong remembered passphrase is asked for again and replaced.
		let third = User("open sesame")
		let wrong = tunnel.secrets.mapValues { _ in "wrong" }
		let replaced = try await open(third, port: port, secrets: wrong)
		XCTAssertEqual(third.asked.withLock { $0 }, [.passphrase])
		XCTAssertEqual(replaced.secrets, tunnel.secrets)
		replaced.close()

		// A port nothing listens on is explained by ssh.
		let nowhere = try await open(User(nil), port: 1, secrets: tunnel.secrets)
		let refused = try await ServerSocket.connect(
			ServerOptions(host: "127.0.0.1", port: 1, user: "", socket: nowhere.socketPath), .tcp)
		_ = try? await refused.read(1)
		try await wait { nowhere.channelFailure != nil }
		XCTAssertNotNil(nowhere.channelFailure)
		refused.cancel()
		nowhere.close()
	}

	func testAddsAnUnknownHostKeyOnlyWhenConfirmed() async throws {
		let login = try XCTUnwrap(SSHLogin(gitAddress: "git@127.0.0.1:team/app.git"))
		let known = folder.appendingPathComponent("known_hosts").path
		func trust(_ answer: Bool) async throws -> Bool {
			try await SSHForward.trustHost(login, environment: [:], cancel: CancelToken(), executable: wrapper) {
				XCTAssertEqual($0.kind, .hostKey)
				return answer
			}
		}
		let declined = try await trust(false)
		XCTAssertFalse(declined)
		XCTAssertFalse(FileManager.default.fileExists(atPath: known))
		let confirmed = try await trust(true)
		XCTAssertTrue(confirmed)
		XCTAssertTrue(try String(contentsOfFile: known, encoding: .utf8).contains("ssh-ed25519"))
		// Known by now, nothing is asked.
		let again = try await trust(true)
		XCTAssertFalse(again)
	}

	func testSharedConnectionRunsCommandsAndEnds() async throws {
		let key = folder.appendingPathComponent("client").path
		let server = RemoteServer(name: "t", kind: .ssh, host: "127.0.0.1", keyFile: key, keepAlive: 5)
		let user = User("open sesame")
		let link = try await RemoteLink.open(server, environment: [:], executable: wrapper) { user.answer($0) }
		XCTAssertEqual(user.asked.withLock { $0 }, [.hostKey, .passphrase])
		XCTAssertTrue(link.isRunning)
		let first = await link.run("printf '%s' \"$((6 * 7))\"")
		XCTAssertEqual(String(decoding: first?.stdout ?? Data(), as: UTF8.self), "42")
		// The second command shares the connection, no question is asked again.
		let second = await link.run("cat", input: Data("in".utf8))
		XCTAssertEqual(String(decoding: second?.stdout ?? Data(), as: UTF8.self), "in")
		XCTAssertEqual(user.asked.withLock { $0.count }, 2)
		try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub dir"), withIntermediateDirectories: false)
		try Data().write(to: folder.appendingPathComponent("sub dir/odd\nname"))
		let entries = await link.list(folder.path)
		XCTAssertEqual(entries?.first, .init(name: "sub dir", isFolder: true))
		let inner = await link.list(folder.path + "/sub dir")
		XCTAssertEqual(inner, [.init(name: "odd\nname", isFolder: false)])
		XCTAssertTrue(entries?.contains(.init(name: "sshd_config", isFolder: false)) == true)
		guard case .content(let config) = await link.read(folder.path + "/sshd_config") else { return XCTFail("not read") }
		XCTAssertTrue(String(decoding: config, as: UTF8.self).hasPrefix("Port "))
		let written = await link.write(folder.path + "/sub dir/new's.txt", Data("up".utf8), expecting: nil)
		XCTAssertEqual(written, .written)
		let refused = await link.write(folder.path + "/sub dir/new's.txt", Data("down".utf8), expecting: Data("old".utf8))
		XCTAssertEqual(refused, .changed)
		let absent = await link.read(folder.path + "/none")
		XCTAssertEqual(absent, .missing)
		XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("sub dir/new's.txt"), encoding: .utf8), "up")
		let leftover = await link.list(folder.path + "/sub dir")
		XCTAssertEqual(leftover?.map(\.name).sorted(), ["new's.txt", "odd\nname"])
		let missing = await link.list(folder.path + "/nowhere")
		XCTAssertNil(missing)
		link.close()
		try await wait { !link.isRunning }
		XCTAssertFalse(link.isRunning)
	}

	func testGivingUpCancelsAndAChangedKeyIsRefused() async throws {
		do {
			_ = try await open(User(nil), port: 1)
			XCTFail("opened")
		} catch is CancellationError {
		}
		try keygen("other", passphrase: "")
		let key = try String(contentsOf: folder.appendingPathComponent("other.pub"), encoding: .utf8)
		let port = try String(contentsOf: folder.appendingPathComponent("ssh_config"), encoding: .utf8)
			.split(whereSeparator: \.isNewline)[0].dropFirst("Port ".count)
		try write("known_hosts", "[127.0.0.1]:\(port) \(key)")
		let user = User("open sesame")
		do {
			_ = try await open(user, port: 1)
			XCTFail("opened")
		} catch let error as DatabaseError {
			XCTAssertEqual(error.message, Strings.database.hostKeyChanged)
		}
		XCTAssertEqual(user.asked.withLock { $0 }, [])
	}

	private func isProcessRunning(_ argument: String) -> Bool {
		ToolProcess.run("/usr/bin/pgrep", ["-f", argument], environment: [:], timeout: 10)?.status == 0
	}

	/// A busy port of a forward in the configuration does not stop the tunnel.
	func testIgnoresATakenForwardOfTheConfiguration() async throws {
		let port = try await greeter()
		let config = try String(contentsOf: folder.appendingPathComponent("ssh_config"), encoding: .utf8)
		try write("ssh_config", config + "LocalForward 127.0.0.1:\(port) 127.0.0.1:1")
		let tunnel = try await open(User("open sesame"), port: port)
		XCTAssertTrue(tunnel.isRunning)
		tunnel.close()
	}

	/// A script in place of `ssh`: it asks for a password and reads the port from a file.
	func testAsksAgainWhenThePortChanges() async throws {
		let path = folder.path
		try write("fake", """
		#!/bin/sh
		for a; do [ "$a" = -G ] && { printf 'user me\\nhostname db\\nport %s\\n' "$(cat '\(path)/port')"; exit; }; done
		"$SSH_ASKPASS" "me@db's password: " >/dev/null
		while [ $# -gt 0 ]; do [ "$1" = -L ] && : > "${2%%:*}"; shift; done
		exec sleep 5
		""")
		chmod(path + "/fake", 0o700)
		var secrets: [String: String] = [:]
		for (port, questions) in [("22", 1), ("22", 0), ("2222", 1)] {
			try write("port", port)
			let user = User("secret")
			let tunnel = try await SSHForward.open(.init(host: "db"), host: "127.0.0.1", port: 1, environment: [:],
			                                       secrets: secrets, executable: path + "/fake") { prompt in
				user.asked.withLock { $0.append(prompt.kind) }
				return SSHAnswer("secret", remember: true)
			}
			XCTAssertEqual(user.asked.withLock { $0.count }, questions, port)
			secrets = tunnel.secrets
			tunnel.close()
		}
		XCTAssertEqual(Set(secrets.keys), ["[me@db:22] me@db's password: ", "[me@db:2222] me@db's password: "])
	}

	/// With a server signing in by password, which an `sshd` of this user cannot: `port|user|password`
	/// of one on 127.0.0.1 that allows forwarding.
	func testSignsInWithAPassword() async throws {
		let parts = ProcessInfo.processInfo.environment["MINORIDE_SSH"]?.components(separatedBy: "|") ?? []
		try XCTSkipUnless(parts.count == 3, "No SSH server configured")
		let (port, user, password) = (parts[0], parts[1], parts[2])
		try write("ssh_config", """
		UserKnownHostsFile \(folder.path)/known_hosts
		GlobalKnownHostsFile /dev/null
		IdentityAgent none
		PubkeyAuthentication no
		Host target
		HostName localhost
		Port 22
		ProxyJump \(user)@127.0.0.1:\(port)
		""")
		let direct = DatabaseConnection.SSHTunnel(host: "127.0.0.1", port: Int(port), user: user)
		let jumping = DatabaseConnection.SSHTunnel(host: "target", user: user)
		for (tunnel, hosts) in [(direct, 1), (jumping, 2)] {
			try? FileManager.default.removeItem(at: folder.appendingPathComponent("known_hosts"))
			let first = User(password, repeats: true)
			let opened = try await open(tunnel, first)
			XCTAssertEqual(first.asked.withLock { $0.filter { $0 == .password }.count }, hosts)
			XCTAssertEqual(opened.secrets.count, hosts)
			let socket = try await ServerSocket.connect(
				ServerOptions(host: "127.0.0.1", port: 22, user: "", socket: opened.socketPath), .tcp)
			let banner = try await socket.read(4)
			XCTAssertEqual(String(decoding: banner, as: UTF8.self), "SSH-")
			socket.cancel()
			opened.close()

			let second = User(nil)
			let again = try await open(tunnel, second, secrets: opened.secrets)
			XCTAssertEqual(second.asked.withLock { $0 }, [])
			again.close()

			let third = User(password, repeats: true)
			let replaced = try await open(tunnel, third, secrets: opened.secrets.mapValues { _ in "wrong" })
			XCTAssertEqual(replaced.secrets, opened.secrets)
			replaced.close()
		}
	}

	private func open(_ tunnel: DatabaseConnection.SSHTunnel, _ user: User,
	                  secrets: [String: String] = [:]) async throws -> SSHForward {
		try await SSHForward.open(tunnel, host: "127.0.0.1", port: 22, environment: [:], secrets: secrets,
		                          executable: wrapper) { user.answer($0) }
	}

	/// With the servers of `MySQLSessionTests` and `PostgresSessionTests`, when configured.
	func testDatabasesThroughTheTunnel() async throws {
		let environment = ProcessInfo.processInfo.environment
		var tried = false
		for name in ["MINORIDE_MYSQL", "MINORIDE_POSTGRES"] {
			let parts = environment[name]?.components(separatedBy: "|") ?? []
			guard parts.count == 4, let port = Int(parts[0]) else { continue }
			tried = true
			let tunnel = try await open(User("open sesame"), port: port)
			let options = ServerOptions(host: "127.0.0.1", port: port, user: parts[1], password: parts[2], database: parts[3],
			                            socket: tunnel.socketPath)
			let session: any DatabaseSession = name == "MINORIDE_MYSQL"
				? try await MySQLSession.open(options, writable: false)
				: try await PostgresSession.open(options, writable: false)
			let result = try await session.run("SELECT 1", limit: 1)
			XCTAssertEqual(result.rows, [[.integer(1)]])
			session.close()
			tunnel.close()
		}
		try XCTSkipUnless(tried, "No database server configured")
	}
}
