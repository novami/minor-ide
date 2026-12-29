import Foundation

/// The classes of a project: where its styles define them and where its pages, components and scripts name them.
/// Read from the files at each question, so nothing gets out of date.
nonisolated struct StyleIndex {
	struct Place: Sendable, Equatable {
		let path: String
		let range: Range<Int>
	}

	struct Sheet {
		let path: String
		let names: [StyleSheet.Name]
		var starts: [StyleSheet.Name] = []
		/// The components that a scoped style belongs to, nil when it is for all pages.
		var scope: Set<String>?
		var isPackage = false
	}

	private struct Block {
		let content: Range<Int>
		let isScoped: Bool
		let lineComments: Bool
		/// `src="./shared.css"`
		let file: String?
	}

	let files: [String]
	let read: (String) -> [UInt8]?
	let sheets: [Sheet]

	static func isStyle(_ path: String) -> Bool { ["css", "scss", "less"].contains((path as NSString).pathExtension.lowercased()) }

	/// Files that may define a class or name one.
	static func isWanted(_ path: String) -> Bool { isStyle(path) || ClassNames.Kind(path: path) != nil }

	/// Not in packages.
	static func isOwn(_ path: String) -> Bool { !path.split(separator: "/").contains { $0 == "vendor" || $0 == "node_modules" } }

	/// With a `name`, only the styles that may define it are read. `packages`: folders with a `node_modules`.
	init(files: [String], of name: String? = nil, packages: [String] = [], read: @escaping (String) -> [UInt8]?) {
		self.files = files
		self.read = read
		let known = Set(files), wanted = name.map { Array($0.utf8) }
		var sheets: [Sheet] = [], scopes: [String: Set<String>] = [:], aliases: [ScriptPaths.Alias]?
		var imported = PackageStyles(folders: packages, read: read)
		for path in files where !Self.isStyle(path) {
			let isScript = if case .script? = ClassNames.Kind(path: path) { true } else { false }
			guard !isScript || !packages.isEmpty, let source = read(path) else { continue }
			imported.add(from: path, source)
			if isScript { continue }
			for block in Self.blocks(in: source) {
				if let file = block.file {
					if block.isScoped {
						if !file.hasPrefix("."), aliases == nil { aliases = ScriptPaths.all(in: known, read: read).flatMap(\.paths.aliases) }
						if let target = Self.resolve(file, from: path, aliases ?? [], known) { scopes[target, default: []].insert(path) }
					}
					continue
				}
				if let wanted, !block.lineComments, wanted.allSatisfy(StyleSheet.isName), !PHPUsages.contains(source, wanted) { continue }
				let style = StyleSheet(source, in: block.content, lineComments: block.lineComments)
				sheets.append(Sheet(path: path, names: style.names, starts: style.starts, scope: block.isScoped ? [path] : nil))
			}
		}
		for path in files where Self.isStyle(path) {
			guard let source = read(path) else { continue }
			imported.add(from: path, source)
			let isPlain = path.lowercased().hasSuffix(".css")
			// `&__title` and `md\:flex` are not written as the whole name.
			if let wanted, isPlain, wanted.allSatisfy(StyleSheet.isName), !PHPUsages.contains(source, wanted) { continue }
			let style = StyleSheet(source, lineComments: !isPlain)
			sheets.append(Sheet(path: path, names: style.names, starts: style.starts, scope: scopes[path]))
		}
		for (path, source) in imported.found {
			let isPlain = path.hasSuffix(".css")
			if let wanted, isPlain, wanted.allSatisfy(StyleSheet.isName), !PHPUsages.contains(source, wanted) { continue }
			sheets.append(Sheet(path: path, names: StyleSheet(source, lineComments: !isPlain).names, isPackage: true))
		}
		self.sheets = sheets
	}

	private static func resolve(_ written: String, from path: String, _ aliases: [ScriptPaths.Alias], _ files: Set<String>) -> String? {
		if written.hasPrefix(".") { return LatteNavigation.join(LatteNavigation.folder(path), written).flatMap { files.contains($0) ? $0 : nil } }
		return aliases.lazy.filter { written.hasPrefix($0.prefix) }
			.compactMap { LatteNavigation.join($0.folder, String(written.dropFirst($0.prefix.count))) }.first(where: files.contains)
	}

	/// The `<style>` elements.
	private static func blocks(in source: [UInt8]) -> [Block] {
		guard PHPUsages.contains(source, Array("<style".utf8)) else { return [] }
		var found: [Block] = [], at = 0
		while let open = LatteTemplate.find("<style", in: source, from: at) {
			at = open + 6
			guard at < source.count, !StyleSheet.isName(source[at]), let start = source[at...].firstIndex(of: UInt8(ascii: ">")) else { continue }
			let attributes = String(decoding: source[at..<start], as: UTF8.self)
			let words = Set(attributes.split { $0.isWhitespace || $0 == "=" || $0 == "/" }.map(String.init))
			let isEmpty = source[start - 1] == UInt8(ascii: "/")
			let end = isEmpty ? start + 1 : LatteTemplate.find("</style", in: source, from: start) ?? source.count
			found.append(Block(content: start + 1..<max(start + 1, end), isScoped: words.contains("scoped") || words.contains("module"),
			                   lineComments: attributes.firstMatch(of: /lang\s*=\s*["']?(scss|less)/) != nil,
			                   file: attributes.firstMatch(of: /\bsrc\s*=\s*["']([^"']+)["']/).map { String($0.output.1) }))
			at = end
		}
		return found
	}

	// MARK: Questions

	/// The class written at a place of a file. `isStyle`: in a selector.
	static func name(at offset: Int, in source: [UInt8], path: String) -> (name: ClassName, isStyle: Bool)? {
		func holds(_ range: Range<Int>) -> Bool { range.lowerBound <= offset && offset <= range.upperBound }
		func style(_ sheet: StyleSheet) -> (ClassName, Bool)? {
			sheet.names.first { holds($0.range) || holds($0.range.lowerBound - 1..<$0.range.upperBound) }.map { (ClassName(text: $0.name, range: $0.range), true) }
		}
		if isStyle(path) { return style(StyleSheet(source, lineComments: !path.lowercased().hasSuffix(".css"))) }
		guard let kind = ClassNames.Kind(path: path) else { return nil }
		if kind != .script, let block = blocks(in: source).first(where: { holds($0.content) }) {
			return style(StyleSheet(source, in: block.content, lineComments: block.lineComments))
		}
		return ClassNames(source, kind: kind).names.first { holds($0.range) }.map { ($0, false) }
	}

	/// The names of classes a file can use, its own first and those of packages last, with the file of each.
	func classes(from path: String) -> [(name: String, path: String)] {
		var seen: Set<String> = [], own: [(name: String, path: String)] = [], others = own, packages = own
		for (sheet, names) in visible(from: path) {
			for name in names where name.role != .extended && seen.insert(name.name).inserted {
				if sheet.path == path || sheet.scope != nil { own.append((name.name, sheet.path)) } else if sheet.isPackage { packages.append((name.name, sheet.path)) } else { others.append((name.name, sheet.path)) }
			}
		}
		return own + others.sorted { $0.name < $1.name } + packages.sorted { $0.name < $1.name }
	}

	/// The best rules of every style that has the class.
	func definitions(of name: ClassName, from path: String) -> [Place] {
		let found = visible(from: path).compactMap { sheet, names -> (sheet: Sheet, names: [StyleSheet.Name])? in
			let names = names.filter { $0.role != .extended && (name.part == .whole ? $0.name == name.text : name.matches($0.name)) }
			// Of a part of a name any class fits, so each has its best rule.
			let best = Dictionary(names.map { ($0.name, $0.role) }, uniquingKeysWith: min)
			return names.isEmpty ? nil : (sheet, names.filter { $0.role == best[$0.name] })
		}
		let hasOwn = found.contains { $0.names.contains { $0.role == .own } }
		let kept = found.filter { found in found.sheet.path == path || found.sheet.scope != nil || !hasOwn || found.names.contains { $0.role == .own } }
		return kept.sorted { ($0.sheet.path == path ? 0 : 1, $0.sheet.path) < ($1.sheet.path == path ? 0 : 1, $1.sheet.path) }
			.flatMap { found in found.names.map { Place(path: found.sheet.path, range: $0.range) } }
	}

	/// Everything that names the class: selectors, pages and scripts. A class of a scoped style only in its components.
	func usages(of name: String, from path: String) -> [Place] {
		var places: [Place] = [], scope: Set<String>?
		for (sheet, names) in visible(from: path) {
			var names = names.filter { $0.name == name }
			// Of a package only its main rules.
			if sheet.isPackage { names = names.filter { $0.role == .own } }
			places += names.map { Place(path: sheet.path, range: $0.range) }
			if let own = sheet.scope, names.contains(where: { !$0.leavesScope }) { scope = (scope ?? []).union(own) }
		}
		let wanted = Array(name.utf8), starts = name.indices.filter { "-_".contains(name[$0]) }.map { Array(name[...$0].utf8) }
		let ends = name.indices.filter { "-_".contains(name[$0]) }.map { Array(name[$0...].utf8) }
		for file in scope.map(Array.init) ?? files {
			guard let kind = ClassNames.Kind(path: file), let source = read(file),
			      PHPUsages.contains(source, wanted) || (starts + ends).contains(where: { PHPUsages.contains(source, $0) }) else { continue }
			places += ClassNames(source, kind: kind).names.filter { $0.matches(name) }.map { Place(path: file, range: $0.range) }
		}
		// The styles and the page of a component go together.
		let order = Dictionary(places.enumerated().map { ($1.path, $0) }) { first, _ in first }
		return places.sorted { (order[$0.path] ?? 0, $0.range.lowerBound) < (order[$1.path] ?? 0, $1.range.lowerBound) }
	}

	/// The styles that apply in a file. Of those scoped to other components only what is meant for others.
	private func visible(from path: String) -> [(sheet: Sheet, names: [StyleSheet.Name])] {
		sheets.compactMap { sheet in
			guard let scope = sheet.scope, sheet.path != path, !scope.contains(path) else { return (sheet, sheet.names) }
			let names = sheet.names.filter(\.leavesScope)
			return names.isEmpty ? nil : (Sheet(path: sheet.path, names: names), names)
		}
	}
}
