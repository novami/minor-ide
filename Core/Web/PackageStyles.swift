import Foundation

/// Styles of npm packages that a project really uses: those its scripts, styles and pages name, with what they import.
nonisolated struct PackageStyles {
	/// Folders with a `node_modules`, the deepest first.
	private let folders: [String]
	private let read: (String) -> [UInt8]?
	private(set) var found: [(path: String, source: [UInt8])] = []
	private var seen: Set<String> = []
	/// Names already looked up in a folder. Many components name the same package.
	private var asked: Set<String> = []
	/// A package may be split into very many files.
	private static let limit = 300

	init(folders: [String], read: @escaping (String) -> [UInt8]?) {
		self.folders = folders.sorted { $0.count > $1.count }
		self.read = read
	}

	/// Adds the package styles named in a file of the project.
	mutating func add(from path: String, _ source: [UInt8]) {
		guard !folders.isEmpty else { return }
		for name in Self.names(in: source) { add(name, from: path) }
	}

	/// `import 'pkg/x.css'`, `@import "pkg"`, `@use "pkg/scss/x"` and `node_modules/pkg/x.css` in any string.
	private static func names(in source: [UInt8]) -> [String] {
		var names: [String] = []
		func isEnd(_ byte: UInt8) -> Bool { byte.isASCIISpace || "\"'`()<>".utf8.contains(byte) }
		for ending in [".css", ".scss", ".less"] {
			var from = 0
			while let at = LatteTemplate.find(ending, in: source, from: from) {
				from = at + ending.utf8.count
				guard from >= source.count || isEnd(source[from]) || source[from] == UInt8(ascii: "?"),
				      let start = source[max(0, at - 300)..<at].lastIndex(where: isEnd) else { continue }
				names.append(String(decoding: source[(start + 1)..<from], as: UTF8.self))
			}
		}
		for rule in ["@import", "@use", "@forward"] {
			var from = 0
			while let at = LatteTemplate.find(rule, in: source, from: from) {
				from = at + rule.utf8.count
				let end = source[from...].prefix(300).firstIndex { $0 == UInt8(ascii: ";") || $0 == 0x0A } ?? min(source.count, from + 300)
				for (index, part) in source[from..<end].split(omittingEmptySubsequences: false, whereSeparator: { $0 == 0x22 || $0 == 0x27 }).enumerated() where index % 2 == 1 {
					names.append(String(decoding: part, as: UTF8.self))
				}
			}
		}
		return names
	}

	private mutating func add(_ written: String, from path: String) {
		var name = written.hasPrefix("~") ? String(written.dropFirst()) : written
		if let range = name.range(of: "node_modules/", options: .backwards) { name = String(name[range.upperBound...]) }
		guard let first = name.first, first.isLetter || first == "@" && !name.hasPrefix("@/"), !name.contains("://"), !name.contains(":") else { return }
		for folder in folders where folder.isEmpty || path.hasPrefix(folder + "/") {
			guard asked.insert(folder + "\n" + name).inserted else { return }
			let parts = name.split(separator: "/"), count = first == "@" ? 2 : 1
			guard parts.count >= count, let base = LatteNavigation.join(folder, "node_modules/" + parts.prefix(count).joined(separator: "/")) else { return }
			let inside = parts.dropFirst(count).joined(separator: "/")
			// Sass puts names together in ways that are not read here, so the finished style of the package is better.
			let isCSS = name.hasSuffix(".css"), main = isCSS ? nil : mainStyle(of: base)
			if let main, add(file: base + "/" + main) { return }
			if !inside.isEmpty, add(file: base + "/" + inside) { return }
			// `bootstrap` alone may be a script, whose style has the same package.
			if !inside.isEmpty, let target = exported(inside, of: base), add(file: base + "/" + target) { return }
		}
	}

	private func package(_ base: String) -> [String: Any]? {
		read(base + "/package.json").flatMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
	}

	private func mainStyle(of base: String) -> String? { (package(base)?["style"] as? String).flatMap(Self.inside) }

	/// `"exports": { "./style.css": "./dist/style.css" }`
	private func exported(_ name: String, of base: String) -> String? {
		func target(_ value: Any?) -> String? {
			if let text = value as? String { return text }
			guard let choices = value as? [String: Any] else { return nil }
			return ["style", "sass", "import", "default"].lazy.compactMap { target(choices[$0]) }.first
		}
		return target((package(base)?["exports"] as? [String: Any])?["./" + name]).flatMap(Self.inside)
	}

	/// Never out of the package.
	private static func inside(_ path: String) -> String? { path.hasPrefix("/") ? nil : LatteNavigation.join("", path) }

	/// Adds the file and the ones it imports, false when there is none.
	private mutating func add(file path: String) -> Bool {
		let folder = LatteNavigation.folder(path), name = LatteNavigation.name(path)
		let names = StyleIndex.isStyle(name) ? [path] : [path + ".css", path + ".scss", folder + "/_" + name + ".scss", path + "/_index.scss", path + "/index.css"]
		for file in names {
			if seen.contains(file) { return true }
			guard found.count < Self.limit, let source = read(file) else { continue }
			seen.insert(file)
			found.append((file, source))
			for imported in Self.names(in: source) where !imported.contains(":") {
				if let next = LatteNavigation.join(LatteNavigation.folder(file), imported), next.contains("node_modules/"), add(file: next) { continue }
				add(imported, from: file)
			}
			return true
		}
		return false
	}
}
