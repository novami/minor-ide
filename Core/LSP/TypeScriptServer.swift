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

/// `typescript-language-server`, which runs the `tsserver` of TypeScript. The app installs it for itself with npm,
/// in the versions and with the checksums below. The project's own TypeScript is used when it has one.
nonisolated public enum TypeScriptServer {
	public static let version = "6.1.0"
	public static let typeScriptVersion = "6.0.3"
	public static let minimumNode = "22.22.2"
	/// Exactly what `lock` says, and no scripts of the packages.
	public static let installArguments = ["ci", "--ignore-scripts", "--no-audit", "--no-fund"]
	/// `npm install` as the user is asked about it.
	public static let packages = "typescript-language-server@\(version) typescript@\(typeScriptVersion)"

	// MARK: Files

	/// Plain JavaScript only where the project describes it for TypeScript: elsewhere a script or two are no reason
	/// to run a server.
	public static func languageID(for file: URL, in root: URL) -> String? {
		switch file.pathExtension.lowercased() {
		case "ts", "mts", "cts": "typescript"
		case "tsx": "typescriptreact"
		case "js", "mjs", "cjs": nearest(["tsconfig.json", "jsconfig.json"], to: file, in: root) == nil ? nil : "javascript"
		case "jsx": nearest(["tsconfig.json", "jsconfig.json"], to: file, in: root) == nil ? nil : "javascriptreact"
		default: nil
		}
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

	public static func folder(in data: URL) -> URL { data.appendingPathComponent("LanguageServers/typescript-\(version)") }

	/// The program that Node runs, nil until it is installed.
	public static func program(in folder: URL) -> URL? {
		let program = folder.appendingPathComponent("node_modules/typescript-language-server/lib/cli.mjs")
		let server = folder.appendingPathComponent("node_modules/typescript/lib/tsserver.js")
		return [program, server].allSatisfy { FileManager.default.isReadableFile(atPath: $0.path) } ? program : nil
	}

	/// An empty folder with the list of packages, to run npm in.
	public static func prepare(in data: URL) throws -> URL {
		let staging = data.appendingPathComponent("LanguageServers/install-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
		try Data(manifest.utf8).write(to: staging.appendingPathComponent("package.json"))
		try Data(lock.utf8).write(to: staging.appendingPathComponent("package-lock.json"))
		return staging
	}

	/// Puts what npm downloaded in place of an older version. False when it is not complete.
	public static func finish(_ staging: URL, in data: URL) -> Bool {
		let files = FileManager.default, folder = folder(in: data)
		defer { try? files.removeItem(at: staging) }
		guard program(in: staging) != nil else { return false }
		for old in (try? files.contentsOfDirectory(atPath: folder.deletingLastPathComponent().path)) ?? [] where old.hasPrefix("typescript-") {
			try? files.removeItem(at: folder.deletingLastPathComponent().appendingPathComponent(old))
		}
		return (try? files.moveItem(at: staging, to: folder)) != nil
	}

	private static let manifest = """
	{"private": true, "dependencies": {"typescript": "\(typeScriptVersion)", "typescript-language-server": "\(version)"}}

	"""
	/// npm refuses files with another checksum.
	private static let lock = """
	{
		"lockfileVersion": 3, "requires": true,
		"packages": {
			"": {"dependencies": {"typescript": "\(typeScriptVersion)", "typescript-language-server": "\(version)"}},
			"node_modules/typescript": {
				"version": "\(typeScriptVersion)", "resolved": "https://registry.npmjs.org/typescript/-/typescript-\(typeScriptVersion).tgz",
				"integrity": "sha512-y2TvuxSZPDyQakkFRPZHKFm+KKVqIisdg9/CZwm9ftvKXLP8NRWj38/ODjNbr43SsoXqNuAisEf1GdCxqWcdBw=="
			},
			"node_modules/typescript-language-server": {
				"version": "\(version)", "resolved": "https://registry.npmjs.org/typescript-language-server/-/typescript-language-server-\(version).tgz",
				"integrity": "sha512-/O/dr2CbvDS1W9jKJcBQxk4WagUQ97oBb8k/eq9cOslsbtAuC2BDPpkcULxE2SEZiPIJvVNLeNjLZe9hQl1zCQ=="
			}
		}
	}

	"""

	// MARK: Running

	/// The TypeScript to run for a file: the project's, else the one installed with the server. `skipped` is the version of the
	/// project's when it has no `tsserver`, as since TypeScript 7.
	public static func library(for file: URL, in root: URL, installed: URL) -> (path: URL, skipped: String?) {
		let own = installed.appendingPathComponent("node_modules/typescript/lib")
		guard let package = nearest(["node_modules/typescript/package.json"], to: file, in: root) else { return (own, nil) }
		let library = package.deletingLastPathComponent().appendingPathComponent("lib")
		if FileManager.default.isReadableFile(atPath: library.appendingPathComponent("tsserver.js").path) { return (library, nil) }
		let json = BoundedRead.data(package, limit: 1 << 20).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
		return (own, json?["version"]?.stringValue ?? "?")
	}

	/// One process instead of two, which takes less memory and is as fast. Nothing is downloaded on the way.
	public static func initializationOptions(library: URL) -> JSONValue {
		[
			"hostInfo": "MinorIDE", "disableAutomaticTypingAcquisition": true,
			"tsserver": ["path": .string(library.path), "useSyntaxServer": "never"],
			"preferences": [
				"includeInlayParameterNameHints": "literals", "includeInlayVariableTypeHints": true,
				"includeInlayVariableTypeHintsWhenTypeMatchesName": false,
			],
		]
	}

	/// Files of Vue are not read yet: that they are not found says nothing about the code.
	static func isReported(_ diagnostic: Diagnostic) -> Bool {
		!(diagnostic.code == "2307" && diagnostic.message.contains(".vue'"))
	}
}
