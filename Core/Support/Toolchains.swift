import Foundation

/// A language toolchain a project can choose among the installed ones.
nonisolated public enum Toolchain: String, CaseIterable, Sendable {
	case php, go
}

/// Installed PHP and Go toolchains and a project's choice of them. Finding them only reads
/// folders. Nothing runs.
nonisolated public struct Toolchains: Sendable {
	static let key = "toolchains"

	public var home: String
	/// Prefixed to the system folders (tests).
	public var system: String

	public init(home: String = NSHomeDirectory(), system: String = "") {
		self.home = home
		self.system = system
	}

	/// The binaries of the installed versions: Homebrew, `/usr/local/go`, asdf, mise,
	/// `~/sdk` and the PATH. One installation reachable by several paths is listed once,
	/// by the path in its own folder where there is one.
	public func installations(_ kind: Toolchain, path: String) -> [String] {
		let tool = kind.rawValue, plugin = kind == .go ? "golang" : tool
		var found: [String] = []
		for prefix in ["/opt/homebrew/opt", "/usr/local/opt"] {
			found += folders(system + prefix) { $0 == tool || $0.hasPrefix(tool + "@") }.map { $0 + "/bin/" + tool }
		}
		if kind == .go { found.append(system + "/usr/local/go/bin/go") }
		let inner = kind == .go ? "/go/bin/go" : "/bin/php"
		found += folders(home + "/.asdf/installs/" + plugin).map { $0 + inner }
		for folder in folders(home + "/.local/share/mise/installs/" + tool) {
			found.append(folder + "/bin/" + tool)
		}
		if kind == .go { found += folders(home + "/sdk") { $0.hasPrefix("go") }.map { $0 + "/bin/go" } }
		// A shim is not an installation: it picks one by its own rules.
		found += path.split(separator: ":").filter { $0.hasPrefix("/") && !$0.hasSuffix("/shims") }.map { $0 + "/" + tool }
		var seen: Set<String> = []
		return found.filter {
			FileManager.default.isExecutableFile(atPath: $0)
				&& seen.insert(URL(fileURLWithPath: $0).resolvingSymlinksInPath().path).inserted
		}
	}

	private func folders(_ parent: String, where matches: (String) -> Bool = { _ in true }) -> [String] {
		let names = (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? []
		return names.filter(matches).sorted { $0.localizedStandardCompare($1) == .orderedDescending }.map { parent + "/" + $0 }
	}

	/// The version `binary` reports, run outside any project, nil when it does not say.
	public static func version(_ kind: Toolchain, binary: String, environment: [String: String]) -> String? {
		var environment = environment
		// The installed Go answers, not one it would download.
		environment["GOTOOLCHAIN"] = "local"
		environment["GOROOT"] = nil
		let result = ToolProcess.run(binary, [kind == .go ? "version" : "--version"], environment: environment,
		                             directory: URL(fileURLWithPath: "/"), timeout: 5, limit: 1 << 16)
		return result.flatMap { ToolCheck.firstVersion(in: String(decoding: $0.stdout, as: UTF8.self)) }
	}

	/// The project's choice from its `.minoride/local.json`. Read it in trusted projects only.
	public static func selection(project: URL) -> [Toolchain: String] {
		let file = SettingsStoreFile.local(project)
		let stored = (try? file.read())?[key] as? [String: String] ?? [:]
		return Dictionary(uniqueKeysWithValues: stored.compactMap { name, path in
			Toolchain(rawValue: name).map { ($0, path) }
		})
	}

	public static func save(_ selection: [Toolchain: String], project: URL) throws {
		let stored = Dictionary(uniqueKeysWithValues: selection.map { ($0.key.rawValue, $0.value) })
		try SettingsStoreFile.local(project).write(stored, for: key)
	}

	/// `login` with the folders of the selected binaries first in the PATH, so that they are
	/// found by name, also by the tools they start. Only an installed toolchain is taken: the
	/// file in the project cannot name another program.
	public func apply(_ selection: [Toolchain: String], to login: LoginEnvironment) -> LoginEnvironment {
		let path = login.values["PATH"] ?? ""
		let chosen = Toolchain.allCases.compactMap { kind -> String? in
			guard let binary = selection[kind], installations(kind, path: path).contains(binary) else { return nil }
			return URL(fileURLWithPath: binary).deletingLastPathComponent().path
		}
		guard !chosen.isEmpty else { return login }
		var result = login
		result.values["PATH"] = (chosen + [path]).joined(separator: ":")
		return result
	}
}
