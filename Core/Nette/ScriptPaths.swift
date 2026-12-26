import Foundation

/// Paths written in `tsconfig.json` or `jsconfig.json`, and the names it gives to folders, as `@/*` for `./src/*`. Vite and webpack
/// have such names in `alias`.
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

	/// What `paths` says, `base` is nil for the folder of the settings that take it over.
	private struct Name {
		let prefix: String
		let written: String
		let base: String?
	}

	private(set) var aliases: [Alias] = []
	private(set) var paths: [Path] = []
	private var names: [Name]?
	private var base: String?

	/// Also `tsconfig.app.json`, which `tsconfig.json` may lead to.
	static func isConfig(_ file: String) -> Bool {
		let name = LatteNavigation.name(file)
		return (name.hasPrefix("tsconfig") || name.hasPrefix("jsconfig")) && name.hasSuffix(".json")
	}

	/// `vite.config.ts`
	private static func isBundler(_ file: String) -> Bool {
		["vite.config.", "vitest.config.", "webpack.config."].contains(where: LatteNavigation.name(file).hasPrefix)
	}

	/// The settings among the files, with what they take over from others by `extends`.
	static func all(in files: Set<String>, read: (String) -> [UInt8]?) -> [(file: String, paths: ScriptPaths)] {
		var found: [String: ScriptPaths] = [:]
		func config(_ file: String, for others: [String]) -> ScriptPaths? {
			if let known = found[file] { return known }
			guard !others.contains(file), let source = read(file) else { return nil }
			let values = values(of: source), folder = LatteNavigation.folder(file)
			let extended = values.filter { $0.keys == ["extends"] && $0.text.hasPrefix(".") }.compactMap { value -> ScriptPaths? in
				guard let path = LatteNavigation.join(folder, value.text) else { return nil }
				return [path, path + ".json"].first(where: files.contains).flatMap { config($0, for: others + [file]) }
			}
			let result = ScriptPaths(config: file, values, extended)
			found[file] = result
			return result
		}
		for file in files.sorted() {
			if isConfig(file) {
				_ = config(file, for: [])
			} else if isBundler(file), let source = read(file) {
				found[file] = ScriptPaths(bundler: file, source)
			}
		}
		return found.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
	}

	private static let options: Set<String> = ["baseUrl", "rootDir", "rootDirs", "outDir", "declarationDir", "typeRoots", "paths"]
	private static let ownFolder = "${configDir}/"

	private init(config file: String, _ values: [(keys: [String], text: String, start: Int)], _ extended: [ScriptPaths]) {
		let folder = LatteNavigation.folder(file)
		base = values.first { $0.keys == ["compilerOptions", "baseUrl"] }.flatMap { LatteNavigation.join(folder, $0.text) } ?? extended.last { $0.base != nil }?.base
		for (keys, text, start) in values {
			let isAlias = keys.count > 2 && keys[1] == "paths"
			switch keys.first {
			case "extends": guard text.hasPrefix(".") else { continue }
			case "compilerOptions": guard keys.count > 1, Self.options.contains(keys[1]) else { continue }
			case "include", "exclude", "files", "references": break
			default: continue
			}
			let isOwn = text.hasPrefix(Self.ownFolder), from = isAlias ? base ?? folder : folder
			guard let written = Self.beforeStar(isOwn ? String(text.dropFirst(Self.ownFolder.count)) : text) else { continue }
			if isAlias, text.hasSuffix("/*"), keys[2].hasSuffix("*"), keys[2].count > 1 {
				names = (names ?? []) + [Name(prefix: String(keys[2].dropLast()), written: written, base: isOwn ? nil : from)]
			}
			if !isOwn, !"/$".contains(written.first ?? "/") { paths.append(Path(start: start, written: written, base: from)) }
		}
		// Own `paths` replace all of those taken over.
		names = names ?? extended.last { $0.names != nil }?.names
		aliases = (names ?? []).compactMap { name in
			guard !name.written.hasPrefix("/"), let target = LatteNavigation.join(name.base ?? folder, name.written) else { return nil }
			return Alias(config: file, prefix: name.prefix, folder: target)
		}
	}

	/// `'@': fileURLToPath(new URL('./src', import.meta.url))`, `'@': path.resolve(__dirname, 'src')` and `{ find: '@', replacement: … }`.
	private init(bundler file: String, _ source: [UInt8]) {
		let text = String(decoding: source, as: UTF8.self), folder = LatteNavigation.folder(file)
		let entry = /(?:["'](?<quoted>[^"'*\n]+)["']|(?<plain>[\w$]+)|find\s*:\s*["'](?<found>[^"'\n]+)["']\s*,\s*replacement)\s*:\s*(?:(?:fileURLToPath\(\s*)?new\s+URL\(\s*["'](?<url>[^"'\n]+)["']\s*,\s*import\.meta\.url|(?:path\.)?(?:resolve|join)\(\s*(?:__dirname|import\.meta\.dirname)\s*,\s*["'](?<path>[^"'\n]+)["']\s*\))/
		// The other settings may have such paths too, as `root` or `outDir`.
		for match in text.matches(of: entry) {
			let line = text[..<match.range.lowerBound].reversed().prefix { !$0.isNewline }
			guard !String(line.reversed()).contains("//"), let written = match.output.url ?? match.output.path, !written.hasPrefix("/"),
			      let target = LatteNavigation.join(folder, String(written)) else { continue }
			// The one in `URL()` is read as an import.
			if match.output.path != nil { paths.append(Path(start: text.utf8.distance(from: text.startIndex, to: written.startIndex), written: String(written), base: folder)) }
			let before = text[..<match.range.lowerBound]
			guard let start = before.range(of: "alias", options: .backwards)?.upperBound, Self.isOpen(before[start...]),
			      let name = match.output.quoted ?? match.output.found ?? match.output.plain else { continue }
			aliases.append(Alias(config: file, prefix: name.hasSuffix("/") ? String(name) : name + "/", folder: target))
		}
	}

	/// Whether `alias: {` goes on at the end of the text.
	private static func isOpen(_ text: Substring) -> Bool {
		var depth = 0, isIn = false
		for character in text {
			if "{[".contains(character) { (depth, isIn) = (depth + 1, true) }
			if "}]".contains(character) { depth -= 1 }
			if isIn, depth <= 0 { return false }
		}
		return isIn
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
