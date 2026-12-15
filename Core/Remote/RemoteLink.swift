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
		 "-T"] + SSHForward.identity(tunnel) + ["--", tunnel.host.trimmingCharacters(in: .whitespaces), command]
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
		return arguments + ["--", server.host.trimmingCharacters(in: .whitespaces), command]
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
