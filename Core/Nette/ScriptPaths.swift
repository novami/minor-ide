import Foundation

/// Paths written in `tsconfig.json` or `jsconfig.json`, and the names it gives to folders, as `@/*` for `./src/*`.
nonisolated struct ScriptPaths: Sendable {
	/// `@/x` in scripts beside or under `config` is `x` in the `folder`.
	struct Alias: Sendable {
		let config: String
		let prefix: String
		let folder: String
	}

	/// A path relative to the folder `base`, without the part after `*`.
	struct Path: Sendable {
		let start: Int
		let written: String
		let base: String
	}

	private(set) var aliases: [Alias] = []
	private(set) var paths: [Path] = []

	/// Also `tsconfig.app.json`, which `tsconfig.json` may lead to.
	static func isConfig(_ file: String) -> Bool {
		let name = LatteNavigation.name(file)
		return (name.hasPrefix("tsconfig") || name.hasPrefix("jsconfig")) && name.hasSuffix(".json")
	}

	private static let options: Set<String> = ["baseUrl", "rootDir", "rootDirs", "outDir", "declarationDir", "typeRoots", "paths"]

	init(config file: String, _ source: [UInt8]) {
		let folder = LatteNavigation.folder(file), values = Self.values(of: source)
		let base = values.first { $0.keys == ["compilerOptions", "baseUrl"] }.flatMap { LatteNavigation.join(folder, $0.text) } ?? folder
		for (keys, text, start) in values {
			let isAlias = keys.count > 2 && keys[1] == "paths"
			switch keys.first {
			case "extends": guard text.hasPrefix(".") else { continue }
			case "compilerOptions": guard keys.count > 1, Self.options.contains(keys[1]) else { continue }
			case "include", "exclude", "files", "references": break
			default: continue
			}
			let from = isAlias ? base : folder
			guard let written = Self.beforeStar(text), !"/$".contains(written.first ?? "/") else { continue }
			paths.append(Path(start: start, written: written, base: from))
			if isAlias, text.hasSuffix("/*"), keys[2].hasSuffix("*"), keys[2].count > 1, let target = LatteNavigation.join(from, written) {
				aliases.append(Alias(config: file, prefix: String(keys[2].dropLast()), folder: target))
			}
		}
	}

	/// `src/` of `src/**/*.ts`, nil when nothing is before the star.
	static func beforeStar(_ text: String) -> String? {
		guard let star = text.firstIndex(of: "*") else { return text }
		return text[..<star].lastIndex(of: "/").map { String(text[...$0]) }
	}

	/// The texts with the keys that lead to them. The file may have comments and commas at the end, so it is not quite JSON.
	private static func values(of source: [UInt8]) -> [(keys: [String], text: String, start: Int)] {
		var found: [(keys: [String], text: String, start: Int)] = [], keys: [String] = [], at = 0
		while at < source.count {
			switch source[at] {
			case UInt8(ascii: "{"), UInt8(ascii: "["): keys.append("")
			case UInt8(ascii: "}"), UInt8(ascii: "]"): _ = keys.popLast()
			case UInt8(ascii: "/") where source[at...].starts(with: "//".utf8):
				at = source[at...].firstIndex(of: UInt8(ascii: "\n")) ?? source.count
			case UInt8(ascii: "/") where source[at...].starts(with: "/*".utf8):
				at += 2
				while at < source.count, !source[at...].starts(with: "*/".utf8) { at += 1 }
				at += 1
			case UInt8(ascii: "\""):
				let start = at + 1
				at = start
				while at < source.count, source[at] != UInt8(ascii: "\"") { at += source[at] == UInt8(ascii: "\\") ? 2 : 1 }
				guard at < source.count else { return found }
				let text = String(decoding: source[start..<at], as: UTF8.self)
				if source[(at + 1)...].first(where: { !" \t\r\n".utf8.contains($0) }) == UInt8(ascii: ":") {
					if !keys.isEmpty { keys[keys.count - 1] = text }
				} else if !text.contains("\\") {
					found.append((keys.filter { !$0.isEmpty }, text, start))
				}
			default: break
			}
			at += 1
		}
		return found
	}
}
