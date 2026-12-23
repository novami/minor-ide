import Foundation

/// What Composer can load: the paths named by `composer.json` and by the installed packages.
/// Only the JSON files are read. Nothing from the project is executed. All paths are relative
/// to the project root and never leave it.
nonisolated public struct PHPAutoload: Equatable, Sendable {
	static let maxManifestSize = 32 << 20

	public private(set) var vendor = "vendor"
	/// Packages are installed, so only their autoloaded files in `vendor` matter.
	public private(set) var hasPackages = false
	public private(set) var folders: Set<String> = []
	public private(set) var files: Set<String> = []
	/// PSR-4 rules of the project itself, the longest prefix first. The prefix has no
	/// trailing `\`, the folder is relative to the project and empty for the project folder.
	public private(set) var psr4: [Rule] = []

	public struct Rule: Equatable, Sendable {
		public let prefix: String
		public let folder: String
	}

	public var installedManifest: String { vendor + "/composer/installed.json" }

	public init() {}

	public init(root: URL) {
		let project = Self.object(root.appendingPathComponent("composer.json")) as? [String: Any] ?? [:]
		vendor = Self.vendor(of: project)
		add(project["autoload"], base: "")
		add(project["autoload-dev"], base: "")

		let installed = Self.object(root.appendingPathComponent(installedManifest))
		// Composer 2 wraps the list, Composer 1 does not.
		guard let packages = (installed as? [String: Any])?["packages"] as? [Any] ?? installed as? [Any] else { return }
		hasPackages = true
		for case let package as [String: Any] in packages {
			let base: String?
			if let path = package["install-path"] as? String {
				base = Self.join(vendor + "/composer", path)
			} else {
				base = (package["name"] as? String).flatMap { Self.join(vendor, $0) }
			}
			if let base, !base.isEmpty { add(package["autoload"], base: base) }
		}
	}

	/// The folder of the project's packages, nil when none are installed.
	static func installedFolder(in root: URL) -> String? {
		let folder = vendor(of: object(root.appendingPathComponent("composer.json")) as? [String: Any] ?? [:])
		return FileManager.default.fileExists(atPath: root.path + "/" + folder + "/composer/installed.json") ? folder : nil
	}

	private static func vendor(of project: [String: Any]) -> String {
		guard let custom = (project["config"] as? [String: Any])?["vendor-dir"] as? String,
		      let path = join("", custom), !path.isEmpty else { return "vendor" }
		return path
	}

	public static func isPHP(_ path: String) -> Bool {
		path.suffix(4).lowercased() == ".php" || LanguageChoices.choice(forPath: path)?.language?.name == SyntaxLanguage.php.name
	}

	/// Whether a file is autoloaded: listed itself, or a PHP file below an autoload folder.
	public func covers(_ path: String) -> Bool {
		if files.contains(path) { return true }
		guard Self.isPHP(path) || path.hasSuffix(".inc") else { return false }
		var folder = Substring(path)
		while let cut = folder.lastIndex(of: "/") {
			folder = folder[..<cut]
			if folders.contains(String(folder)) { return true }
		}
		return false
	}

	/// Whether a folder contains autoloaded paths or lies below an autoload folder.
	public func touches(_ folder: String) -> Bool {
		let prefix = folder + "/"
		if folders.contains(where: { $0 == folder || $0.hasPrefix(prefix) || folder.hasPrefix($0 + "/") }) { return true }
		return files.contains { $0.hasPrefix(prefix) }
	}

	private mutating func add(_ section: Any?, base: String) {
		guard let section = section as? [String: Any] else { return }
		var entries: [String] = []
		if base.isEmpty, let rules = section["psr-4"] as? [String: Any] {
			for (prefix, value) in rules {
				for entry in value as? [String] ?? (value as? String).map({ [$0] }) ?? [] {
					guard let folder = Self.join(base, entry) else { continue }
					let trimmed = prefix.hasSuffix("\\") ? String(prefix.dropLast()) : prefix
					psr4.append(Rule(prefix: trimmed, folder: folder))
				}
			}
			psr4.sort { ($0.prefix.count, $1.prefix) > ($1.prefix.count, $0.prefix) }
		}
		for key in ["psr-4", "psr-0"] {
			for value in (section[key] as? [String: Any] ?? [:]).values {
				entries += value as? [String] ?? (value as? String).map { [$0] } ?? []
			}
		}
		entries += section["classmap"] as? [String] ?? []
		for entry in entries {
			// The project folder itself is indexed anyway.
			guard let path = Self.join(base, entry), !path.isEmpty else { continue }
			// A classmap entry may name a single file.
			if Self.isPHP(path) || path.hasSuffix(".inc") {
				files.insert(path)
			} else {
				folders.insert(path)
			}
		}
		for entry in section["files"] as? [String] ?? [] {
			if let path = Self.join(base, entry), !path.isEmpty { files.insert(path) }
		}
	}

	/// `base/path` without `.` and `..`, nil when it leaves the project.
	static func join(_ base: String, _ path: String) -> String? {
		// The system stops a path at a NUL, so `..\0` would be read as `..`.
		guard !path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
		var parts = base.split(separator: "/")
		for part in path.split(separator: "/") {
			switch part {
			case ".": break
			case "..":
				if parts.isEmpty { return nil }
				parts.removeLast()
			default: parts.append(part)
			}
		}
		return parts.joined(separator: "/")
	}

	private static func object(_ url: URL) -> Any? {
		guard let data = BoundedRead.data(url, limit: maxManifestSize) else { return nil }
		return try? JSONSerialization.jsonObject(with: data)
	}
}
