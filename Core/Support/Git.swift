import Foundation

/// Runs the user's `git` (path and environment from the login shell). Arguments are always
/// an array, never a shell string. Callers check the project's trust first (Restricted Mode
/// runs no Git).
nonisolated public struct GitTool: Sendable {
	public let path: String
	public let environment: [String: String]
	/// Gets the progress of the commands that tell it.
	public var onProgress: (@Sendable (GitProgress.Step) -> Void)?

	public init(path: String, environment: [String: String]) {
		self.path = path
		var env = environment
		env["GIT_TERMINAL_PROMPT"] = "0" // no hidden password prompt on a missing terminal
		env["GIT_OPTIONAL_LOCKS"] = "0" // reading must not take the index lock
		// SSH only with a known host key, and no prompts (keys come from ssh-agent).
		if env["GIT_SSH_COMMAND"] == nil { env["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes -o StrictHostKeyChecking=yes" }
		Self.addConfig(["safe.bareRepository": "explicit", // a planted bare layout is never discovered
		                "core.fsmonitor": "false"], to: &env) // a repository's config must not name a program
		self.environment = env
	}

	/// Appends command-line level settings (they outrank the repository's own config).
	private static func addConfig(_ settings: [String: String], to env: inout [String: String]) {
		var count = env["GIT_CONFIG_COUNT"].flatMap { Int($0) } ?? 0
		for (key, value) in settings.sorted(by: { $0.key < $1.key }) {
			env["GIT_CONFIG_KEY_\(count)"] = key
			env["GIT_CONFIG_VALUE_\(count)"] = value
			count += 1
		}
		env["GIT_CONFIG_COUNT"] = String(count)
	}

	/// Runs git in `directory` and waits (call off the main thread). `onStderr` gets error
	/// output as it comes (clone progress). nil when git could not start or timed out.
	public func run(_ arguments: [String], in directory: URL, timeout: TimeInterval = 30,
	                onStderr: (@Sendable (Data) -> Void)? = nil, input: Data? = nil,
	                cancel: CancelToken? = nil) -> ToolProcess.Output? {
		ToolProcess.run(path, arguments, environment: environment, directory: directory, input: input,
		                timeout: timeout, cancel: cancel, onError: onStderr)
	}

	/// The committed content of `file` at HEAD, nil when it is untracked, outside a repository
	/// or git fails.
	public func headContents(of file: URL) -> Data? {
		let dir = file.deletingLastPathComponent()
		guard let r = run(["cat-file", "blob", "HEAD:./" + file.lastPathComponent], in: dir), r.status == 0 else { return nil }
		return r.stdout
	}
}

/// Addresses accepted by Clone Git Repository.
nonisolated public enum GitAddress {
	public enum Problem: Equatable, Sendable {
		case unsupported
		/// `http://` and `git://` can be read and changed on the way.
		case unencrypted
		/// It would show in the process table and stay in `.git/config`.
		case secret
	}

	public static func isValid(_ text: String) -> Bool { problem(text) == nil }

	/// https, ssh and scp-like `user@host:path` addresses are accepted. Never an option ("-…")
	/// or a transport that runs commands (`ext::`).
	public static func problem(_ text: String) -> Problem? {
		let s = text.trimmingCharacters(in: .whitespaces)
		guard !s.isEmpty, !s.hasPrefix("-"), !s.contains(" "), !s.contains("::") else { return .unsupported }
		let lower = s.lowercased()
		if ["http://", "git://"].contains(where: { lower.hasPrefix($0) }) { return .unencrypted }
		if lower.hasPrefix("https://") || lower.hasPrefix("ssh://") {
			guard let url = URL(string: s), url.host?.isEmpty == false else { return .unsupported }
			// Over HTTPS a token is often written as the user name.
			let secret = url.password != nil || lower.hasPrefix("https://") && url.user != nil
			return secret ? .secret : nil
		}
		// scp-like: [user@]host:path (other schemes, file:// included, are not offered)
		guard !s.contains("://"), let colon = s.firstIndex(of: ":"), colon != s.startIndex, !s[..<colon].contains("/"),
		      s.index(after: colon) < s.endIndex else { return .unsupported }
		return nil
	}

	/// The address for display: a password or token written into it is left out.
	public static func withoutSecret(_ address: String) -> String {
		guard var parts = URLComponents(string: address), let scheme = parts.scheme?.lowercased(),
		      parts.password != nil || scheme.hasPrefix("http") && parts.user != nil else { return address }
		if scheme.hasPrefix("http") { parts.user = nil }
		parts.password = nil
		return parts.string ?? address
	}

	/// "https://host/owner/repo.git" → "repo".
	public static func folderName(for address: String) -> String {
		var s = address.trimmingCharacters(in: .whitespaces)
		while s.hasSuffix("/") { s.removeLast() }
		var last = s.split(whereSeparator: { $0 == "/" || $0 == ":" }).last.map(String.init) ?? ""
		if last.lowercased().hasSuffix(".git") { last.removeLast(4) }
		return last
	}

	/// A folder name for the clone: one component, never hidden. `.git` or `.config` taken from
	/// the address would make the remote's files the Git or tool configuration of the parent folder.
	public static func isSafeFolderName(_ name: String) -> Bool {
		!name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains("\0")
	}
}
