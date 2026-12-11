import Foundation

/// One parsed `.editorconfig` file (https://spec.editorconfig.org).
nonisolated public struct EditorConfigFile: Sendable {
	public struct Section: Sendable {
		public let glob: String
		public let properties: [String: String]
		let pattern: Glob
	}

	/// What the globs of one file may cost: alternatives × length, summed. Sections past it are
	/// ignored, so a hostile file cannot fill the memory. Real files use a tiny part.
	static let globBudget = 1 << 18

	public var root = false
	public var sections: [Section] = []

	public init(parsing text: String) {
		var glob: String?
		var props: [String: String] = [:]
		var budget = Self.globBudget
		func flush() {
			guard let g = glob, budget > 0 else { return }
			let pattern = EditorConfigFile.pattern(for: g)
			// A glob refused for too many alternatives was still expanded up to the limit.
			let alternatives = pattern.alternativeCount == 0 ? Glob.maxAlternatives : pattern.alternativeCount
			budget -= alternatives * max(1, g.unicodeScalars.count)
			sections.append(Section(glob: g, properties: props, pattern: pattern))
		}
		for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
			let line = raw.trimmingCharacters(in: .whitespaces)
			if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
			if line.hasPrefix("["), line.hasSuffix("]") {
				flush()
				glob = String(line.dropFirst().dropLast())
				props = [:]
				continue
			}
			guard let eq = line.firstIndex(of: "=") else { continue }
			let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
			let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
			if glob == nil {
				if key == "root" { root = value.lowercased() == "true" }
			} else {
				props[key] = value
			}
		}
		flush()
	}

	/// Properties for a path relative to this file's directory (forward slashes).
	public func properties(forRelativePath path: String) -> [String: String] {
		var result: [String: String] = [:]
		for s in sections where s.pattern.matches(path) {
			result.merge(s.properties) { $1 }
		}
		return result
	}

	/// Globs without "/" match at any depth.
	static func pattern(for glob: String) -> Glob {
		let anchored = glob.contains("/")
		return Glob(glob.hasPrefix("/") ? glob.dropFirst() : glob[...], braces: true, anyDepth: !anchored)
	}
}

nonisolated public enum EditorConfig {
	/// Collects properties for a file from `.editorconfig` files in its directory and the parents,
	/// stopping at `root = true`. Closer files win.
	public static func properties(forFile path: String, read: (String) -> String? = { BoundedRead.text(URL(fileURLWithPath: $0)) }) -> [String: String] {
		var files: [(dir: String, file: EditorConfigFile)] = []
		var dir = (path as NSString).deletingLastPathComponent
		while true {
			if let text = read((dir as NSString).appendingPathComponent(".editorconfig")) {
				let f = EditorConfigFile(parsing: text)
				files.append((dir, f))
				if f.root { break }
			}
			let parent = (dir as NSString).deletingLastPathComponent
			if parent == dir || dir.isEmpty { break }
			dir = parent
		}
		var result: [String: String] = [:]
		for (dir, file) in files.reversed() {
			let prefix = dir.hasSuffix("/") ? dir : dir + "/"
			guard path.hasPrefix(prefix) else { continue }
			result.merge(file.properties(forRelativePath: String(path.dropFirst(prefix.count)))) { $1 }
		}
		return result
	}
}
