import Foundation

/// The language servers the app works with, one process of each for a project at most.
nonisolated public enum LanguageServerKind: CaseIterable, Sendable {
	case go, typeScript

	public var name: String {
		switch self {
		case .go: Gopls.name
		case .typeScript: "TypeScript"
		}
	}

	/// Language identifier of a file of the project `root` that the server handles, nil for other files.
	public func languageID(for file: URL, in root: URL) -> String? {
		switch self {
		case .go: Gopls.languageID(forPath: file.path)
		case .typeScript: TypeScriptServer.languageID(for: file, in: root)
		}
	}
}

/// `typescript-language-server`, which runs the `tsserver` of TypeScript, and the server of Vue beside it. The app installs
/// them for itself with npm, in the versions and with the checksums of `Resources/LanguageServers`. The project's own
/// TypeScript is used when it has one.
nonisolated public enum TypeScriptServer {
	public static let version = "6.1.0"
	public static let typeScriptVersion = "6.0.3"
	public static let minimumNode = "22.22.2"
	public static let vueVersion = "3.4.4"
	/// Exactly what `package-lock.json` says, and no scripts of the packages.
	public static let installArguments = ["ci", "--ignore-scripts", "--no-audit", "--no-fund"]
	/// `npm install` as the user is asked about it.
	public static let packages = "typescript-language-server@\(version) typescript@\(typeScriptVersion) @vue/language-server@\(vueVersion)"

	// MARK: Files

	/// Plain JavaScript only where the project describes it for TypeScript: elsewhere a script or two are no reason
	/// to run a server.
	public static func languageID(for file: URL, in root: URL) -> String? {
		switch file.pathExtension.lowercased() {
		case "ts", "mts", "cts": "typescript"
		case "tsx": "typescriptreact"
		case "js", "mjs", "cjs": nearest(["tsconfig.json", "jsconfig.json"], to: file, in: root) == nil ? nil : "javascript"
		case "jsx": nearest(["tsconfig.json", "jsconfig.json"], to: file, in: root) == nil ? nil : "javascriptreact"
		case "vue": hasOldVue(near: file, in: root) ? nil : "vue"
		default: nil
		}
	}

	/// Vue 2, which its server no longer knows.
	private static func hasOldVue(near file: URL, in root: URL) -> Bool { (vueMajor(near: file, in: root) ?? 3) < 3 }

	private static func vueMajor(near file: URL, in root: URL) -> Int? {
		nearest(["node_modules/vue/package.json"], to: file, in: root).flatMap(version).flatMap { Int($0.prefix { $0 != "." }) }
	}

	private static func version(of package: URL) -> String? {
		BoundedRead.data(package, limit: 1 << 20).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }?["version"]?.stringValue
	}

	/// Whether TypeScript has to understand Vue files: that takes more memory, so only in a project with Vue.
	public static func needsVue(for file: URL, in root: URL) -> Bool {
		file.pathExtension.lowercased() == "vue" || (vueMajor(near: file, in: root) ?? 0) >= 3
	}

	/// The first of the files in the folder of `file` or one above it, up to the project's.
	static func nearest(_ names: [String], to file: URL, in root: URL) -> URL? {
		let top = root.standardizedFileURL.path
		var folder = file.standardizedFileURL.deletingLastPathComponent()
		while folder.path == top || folder.path.hasPrefix(top + "/") {
			for name in names {
				let found = folder.appendingPathComponent(name)
				if FileManager.default.fileExists(atPath: found.path) { return found }
			}
			folder.deleteLastPathComponent()
		}
		return nil
	}

	// MARK: Installation

	public static func folder(in data: URL) -> URL { data.appendingPathComponent("LanguageServers/typescript-\(version)-vue-\(vueVersion)") }

	/// The program that Node runs, nil until it is installed.
	public static func program(in folder: URL) -> URL? {
		let program = folder.appendingPathComponent("node_modules/typescript-language-server/lib/cli.mjs")
		let server = folder.appendingPathComponent("node_modules/typescript/lib/tsserver.js")
		return [program, server, vueProgram(in: folder)].allSatisfy { FileManager.default.isReadableFile(atPath: $0.path) } ? program : nil
	}

	public static func vueProgram(in folder: URL) -> URL { folder.appendingPathComponent("node_modules/@vue/language-server/bin/vue-language-server.js") }

	/// An empty folder with the list of packages, to run npm in.
	public static func prepare(in data: URL) throws -> URL {
		let servers = data.appendingPathComponent("LanguageServers")
		// Left by a crash.
		for old in (try? FileManager.default.contentsOfDirectory(at: servers, includingPropertiesForKeys: [.creationDateKey])) ?? [] where old.lastPathComponent.hasPrefix("install-") {
			if let made = try? old.resourceValues(forKeys: [.creationDateKey]).creationDate, made.timeIntervalSinceNow < -3600 { try? FileManager.default.removeItem(at: old) }
		}
		let staging = servers.appendingPathComponent("install-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
		for name in ["package", "package-lock"] {
			guard let file = Bundle.main.url(forResource: name, withExtension: "json", subdirectory: "LanguageServers") else { throw CocoaError(.fileNoSuchFile) }
			try FileManager.default.copyItem(at: file, to: staging.appendingPathComponent(file.lastPathComponent))
		}
		return staging
	}

	/// Puts what npm downloaded in place of an older version. False when it is not complete.
	public static func finish(_ staging: URL, in data: URL) -> Bool {
		let files = FileManager.default, folder = folder(in: data)
		defer { try? files.removeItem(at: staging) }
		// Another project was faster, and its server may run from there.
		if program(in: folder) != nil { return true }
		guard program(in: staging) != nil else { return false }
		for old in (try? files.contentsOfDirectory(atPath: folder.deletingLastPathComponent().path)) ?? [] where old.hasPrefix("typescript-") {
			try? files.removeItem(at: folder.deletingLastPathComponent().appendingPathComponent(old))
		}
		return (try? files.moveItem(at: staging, to: folder)) != nil
	}

	// MARK: Running

	/// The TypeScript to run for a file: the project's, else the one installed with the server. `skipped` is the version of the
	/// project's when it has no `tsserver`, as since TypeScript 7.
	public static func library(for file: URL, in root: URL, installed: URL) -> (path: URL, skipped: String?) {
		let own = installed.appendingPathComponent("node_modules/typescript/lib")
		guard let package = nearest(["node_modules/typescript/package.json"], to: file, in: root) else { return (own, nil) }
		let library = package.deletingLastPathComponent().appendingPathComponent("lib")
		if FileManager.default.isReadableFile(atPath: library.appendingPathComponent("tsserver.js").path) { return (library, nil) }
		return (own, version(of: package) ?? "?")
	}

	/// One process instead of two, which takes less memory and is as fast. Nothing is downloaded on the way.
	/// `installed` is the folder of the servers when TypeScript has to understand Vue.
	public static func initializationOptions(library: URL, vueFrom installed: URL? = nil) -> JSONValue {
		let plugins: [JSONValue] = installed.map {
			[["name": "@vue/typescript-plugin", "location": .string($0.appendingPathComponent("node_modules/@vue/language-server").path), "languages": ["vue"]]]
		} ?? []
		return [
			"hostInfo": "MinorIDE", "disableAutomaticTypingAcquisition": true, "plugins": .array(plugins),
			"tsserver": ["path": .string(library.path), "useSyntaxServer": "never"],
			"preferences": [
				"includeInlayParameterNameHints": "literals", "includeInlayVariableTypeHints": true,
				"includeInlayVariableTypeHintsWhenTypeMatchesName": false,
			],
		]
	}

	/// Of the server of Vue. Templates keep their layout, as everyone breaks their attributes in another way.
	public static let vueSettings: JSONValue = {
		let styles: JSONValue = ["format": ["newlineBetweenRules": false, "newlineBetweenSelectors": false, "spaceAroundSelectorSeparator": true]]
		return ["vue": ["format": ["template": ["enabled": false]]], "css": styles, "scss": styles, "less": styles]
	}()

	/// Without Vue its files are not read: that they are not found says nothing about the code.
	static func isReported(_ diagnostic: Diagnostic) -> Bool {
		!(diagnostic.code == "2307" && diagnostic.message.contains(".vue'"))
	}
}
