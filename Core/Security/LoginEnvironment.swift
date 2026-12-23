import Foundation

/// Environment for the tools MinorIDE starts (D22). An app opened from the Finder does not
/// get the PATH of the Terminal (no /opt/homebrew/bin), so it is read once from the user's
/// login interactive shell. The command is a constant without user data. The output is
/// taken between random markers because .zshrc may print. On failure or timeout the app's
/// own PATH gets the usual tool folders appended.
nonisolated public struct LoginEnvironment: Sendable, Equatable {
	/// Variables taken over from the shell.
	public static let keys = ["PATH", "GOPATH", "GOPRIVATE", "GOFLAGS", "SSH_AUTH_SOCK",
	                          "DOCKER_HOST", "DOCKER_CONTEXT"]

	public var values: [String: String]
	/// False when the shell failed or timed out and the fallback was used.
	public var fromShell: Bool

	public static func load(shell: String = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh",
	                        environment: [String: String] = ProcessInfo.processInfo.environment,
	                        timeout: TimeInterval = 5) -> LoginEnvironment {
		let marker = "MINORIDE-ENV-" + UUID().uuidString
		let result = ToolProcess.run(shell, ["-l", "-i", "-c", "printf '%s' \(marker); /usr/bin/env -0; printf '%s' \(marker)"],
		                             environment: environment, timeout: timeout, limit: 8 << 20)
		guard let result, result.status == 0, let values = parse(result.stdout, marker: marker) else { return fallback(environment) }
		return LoginEnvironment(values: values, fromShell: true)
	}

	/// The `env -0` output between the two markers, reduced to `keys`.
	static func parse(_ data: Data, marker: String) -> [String: String]? {
		let text = String(decoding: data, as: UTF8.self)
		guard let start = text.range(of: marker),
		      let end = text.range(of: marker, range: start.upperBound..<text.endIndex) else { return nil }
		var values: [String: String] = [:]
		for entry in text[start.upperBound..<end.lowerBound].split(separator: "\0") {
			guard let eq = entry.firstIndex(of: "=") else { continue }
			let key = String(entry[..<eq])
			if keys.contains(key) { values[key] = String(entry[entry.index(after: eq)...]) }
		}
		return values["PATH"] == nil ? nil : values
	}

	static func fallback(_ environment: [String: String]) -> LoginEnvironment {
		var values = environment.filter { keys.contains($0.key) }
		let home = FileManager.default.homeDirectoryForCurrentUser.path
		var path = (values["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
		for extra in ["/opt/homebrew/bin", "/usr/local/bin", home + "/go/bin"] where !path.contains(extra) { path.append(extra) }
		values["PATH"] = path.joined(separator: ":")
		return LoginEnvironment(values: values, fromShell: false)
	}

	/// The full path of `tool` in this PATH, or nil.
	public func which(_ tool: String) -> String? { candidates(tool).first }

	/// The first Git in this PATH that starts, or nil (call off the main thread). An old one for another
	/// processor may be left in `/usr/local/bin`, before the one of the system.
	public func workingGit(environment: [String: String]) -> String? {
		candidates("git").first { ToolProcess.run($0, ["--version"], environment: environment, timeout: 5)?.status == 0 }
	}

	private func candidates(_ tool: String) -> [String] {
		(values["PATH"] ?? "").split(separator: ":")
			.filter { $0.hasPrefix("/") } // never "." or relative
			.map { $0 + "/" + tool }
			.filter { FileManager.default.isExecutableFile(atPath: $0) }
	}
}
