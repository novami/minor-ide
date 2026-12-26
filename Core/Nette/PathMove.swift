import Foundation

/// Moves or renames a file or folder of the project with the paths that lead to it and out of it: `{include '../row.latte'}`,
/// `__DIR__ . '/../x.php'`, `includes` of NEON and imports of scripts and styles, relative or by a name from `tsconfig.json` or Vite. Other mentions of the path are only possible.
nonisolated struct PathMove: Sendable {
	enum Refusal: Error, Equatable { case invalidPath, taken, intoItself }

	struct Edit: Equatable, Sendable {
		let range: Range<Int32>
		let text: String
	}

	struct Plan: Sendable {
		let target: String
		var edits: [String: [Edit]] = [:]
		var possible: [PossibleChange] = []
		/// What stands now where something changes, in lowercase.
		var replaced: Set<String> = []
	}

	/// A path written against a known folder.
	private struct Reference {
		let file: String
		let start: Int
		let written: String
		/// How many folders above the one of the file it starts.
		let above: Int
		/// Where it leads, relative to the project.
		let target: String
		/// `/x` follows `__DIR__`, a script needs `./x`.
		let lead: String
		/// The end of the target that a script leaves out, `.ts` or `/index.ts`, and what it writes instead, as `.js`.
		var cut = "", instead = ""
		/// The folder it starts from when that is not the one of the file.
		var base: String?
		var alias: ScriptPaths.Alias?
		/// Whether there is something where it leads.
		var isFound = true
	}

	/// A path from somewhere else, as `%appDir%/model` or `@/components/Row.vue`.
	private struct Mention {
		let file: String
		let start: Int
		let written: String
		/// What the written part is relative to.
		let base: String
		let ending: String
	}

	/// Relative to the project.
	let path: String
	private var references: [Reference] = []
	private var mentions: [Mention] = []
	private var aliases: [ScriptPaths.Alias] = []
	/// Folders that a variable part continues, which may lead here.
	private var open: [(file: String, range: Range<Int>)] = []

	/// Paths that are understood here, so they are right after the plan whether they change or not.
	var understood: [String: [Range<Int32>]] {
		references.reduce(into: [:]) { if $1.isFound { $0[$1.file, default: []].append(Int32($1.start)..<Int32($1.start + $1.written.utf8.count)) } }
	}

	/// The files where something may change.
	var files: Set<String> { Set(references.map(\.file) + mentions.map(\.file) + open.map(\.file)) }

	/// `code` are PHP files, templates and NEON, `pages` scripts, styles and settings.
	init(_ path: String, code: [String], pages: [String], index: PHPIndex, read stored: (String) -> [UInt8]?) {
		self.path = path
		let known = Set(code + pages), name = Array(LatteNavigation.name(path).utf8), stem = Array(Self.stem(LatteNavigation.name(path)).utf8)
		// A folder is imported by its index, which only its name says, or `..`.
		let isIndex = Self.stem(LatteNavigation.name(path)) == "index"
		for (file, paths) in ScriptPaths.all(in: Set(pages), read: stored) { read(config: paths, file, known) }
		// The nearest one and the longest name first.
		aliases.sort { (LatteNavigation.folder($0.config).count, $0.prefix.count, $0.config) > (LatteNavigation.folder($1.config).count, $1.prefix.count, $1.config) }
		for file in code.sorted() + pages.sorted() {
			guard let source = stored(file) else { continue }
			// A file that stays has something to say only when it names what moves.
			let isMoved = Self.isInside(file, path)
			guard isMoved || isIndex && known.contains(file) && !code.contains(file) || PHPUsages.contains(source, stem) || PHPUsages.contains(source, Array("__DIR__".utf8)) else { continue }
			if file.hasSuffix(".latte") {
				read(latte: source, file)
			} else if PHPReading.isNEON(file) {
				read(neon: source, file)
			} else if PHPAutoload.isPHP(file) {
				read(php: source, file, index, name)
				continue
			} else if !file.hasSuffix(".json") {
				read(script: source, file, known)
			}
			read(text: source, 0..<source.count, file, name, isPage: LattePages.extensions.contains((file as NSString).pathExtension.lowercased()))
		}
		// What is certain is not asked about.
		let certain = Dictionary(grouping: references, by: \.file)
		mentions.removeAll { mention in
			certain[mention.file, default: []].contains { $0.start < mention.start + mention.written.utf8.count && mention.start < $0.start + $0.written.utf8.count }
		}
	}

	static func isInside(_ file: String, _ folder: String) -> Bool { file == folder || file.hasPrefix(folder + "/") }

	/// Where a file or folder is after the move.
	static func moved(_ file: String, from old: String, to new: String) -> String {
		isInside(file, old) ? new + file.dropFirst(old.count) : file
	}

	// MARK: Reading

	private mutating func add(_ written: String, at start: Int, in file: String, above: Int = 0, lead: String = "") {
		guard let base = Self.folder(above, of: file), let target = LatteNavigation.join(base, written) else { return }
		references.append(Reference(file: file, start: start, written: written, above: above, target: target, lead: lead))
	}

	private static func folder(_ above: Int, of file: String) -> String? {
		LatteNavigation.join(LatteNavigation.folder(file), Array(repeating: "..", count: above).joined(separator: "/"))
	}

	private mutating func read(latte source: [UInt8], _ file: String) {
		for tag in LatteTemplate(source: source).tags {
			guard let written = LatteBlocks.inclusion(tag, source)?.file, !written.text.hasPrefix("/"), !written.text.contains(":") else { continue }
			add(written.text, at: written.start, in: file)
		}
	}

	/// The files listed under `includes`.
	private mutating func read(neon source: [UInt8], _ file: String) {
		var isIncluding = false, start = 0
		for line in source.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
			defer { start += line.count + 1 }
			guard let first = line.first else { continue }
			if !" \t-#\r".utf8.contains(first) { isIncluding = line.starts(with: Array("includes:".utf8)) }
			guard isIncluding else { continue }
			for word in Self.words(source, start..<start + line.count) {
				let text = String(decoding: source[word], as: UTF8.self)
				if text.hasSuffix(".neon") || text.hasSuffix(".php"), !text.hasPrefix("/"), !text.contains("%"), !line[..<word.lowerBound].contains(UInt8(ascii: "#")) {
					add(text, at: word.lowerBound, in: file)
				}
			}
		}
	}

	private mutating func read(php source: [UInt8], _ file: String, _ index: PHPIndex, _ name: [UInt8]) {
		let named = Self.places(of: name, in: source, 0..<source.count), isNamed = !named.isEmpty
		let hasFolder = [Array("__DIR__".utf8), Array("__FILE__".utf8)].contains { PHPUsages.contains(source, $0) }
		guard isNamed || hasFolder else { return }
		let finder = PHPDefinition(index: index, path: file, unsaved: { _ in nil }, tree: PHPParser.parse(source)), tree = finder.tree
		/// Folders above the one of the file, nil for another expression.
		func above(_ node: Int) -> Int? {
			let parts = tree.children(of: node)
			switch tree.nodes[node].kind {
			case .parenthesized: return parts.first.flatMap(above)
			case .call where parts.first.map(tree.text(of:))?.lowercased() == "dirname":
				let values = finder.values(of: node)
				guard let value = values.first, values.count < 3, let levels = values.count == 2 ? finder.key(values[1]).flatMap({ Int($0) }) : 1, levels > 0 else { return nil }
				return tree.text(of: value) == "__FILE__" ? levels - 1 : above(value).map { $0 + levels }
			default: return tree.text(of: node) == "__DIR__" ? 0 : nil
			}
		}
		/// `isOpen` when something not known follows.
		func add(_ text: Substring, at start: Int, above: Int, isOpen: Bool) {
			let written = isOpen ? text.lastIndex(of: "/").map { text[...$0] } ?? "" : text
			guard written.hasPrefix("/"), !written.contains("\\") else { return }
			self.add(String(written), at: start, in: file, above: above, lead: "/")
			if isOpen, let target = references.last?.target, references.last?.start == start, !target.isEmpty, path.hasPrefix(target + "/") {
				open.append((file, start..<start + written.utf8.count))
			}
		}
		var continued: Set<Int> = []
		for node in tree.nodes.indices where tree.nodes[node].kind == .binary {
			if let first = tree.children(of: node).first, finder.operatorText(after: first) == "." { continued.insert(first) }
		}
		for node in tree.nodes.indices {
			let parts = tree.children(of: node)
			switch tree.nodes[node].kind {
			case .binary where parts.count == 2 && finder.operatorText(after: parts[0]) == ".":
				guard let folders = above(parts[0]), [.literal, .interpolatedString].contains(tree.nodes[parts[1]].kind) else { continue }
				let start = Int(tree.tokens[Int(tree.nodes[parts[1]].firstToken)].start) + 1
				if let text = finder.key(parts[1]) {
					add(text[...], at: start, above: folders, isOpen: continued.contains(node))
				} else if tree.nodes[parts[1]].kind == .interpolatedString, tree.text(of: parts[1]).hasPrefix("\"") {
					add(tree.text(of: parts[1]).dropFirst().prefix { !"${\\".contains($0) }, at: start, above: folders, isOpen: true)
				}
			case .call where parts.first.map(tree.text(of:))?.lowercased() == "sprintf":
				let values = finder.values(of: node)
				guard values.count > 1, let format = finder.key(values[0]), format.hasPrefix("%s/"), let folders = above(values[1]) else { continue }
				let text = format.dropFirst(2).prefix { $0 != "%" }
				add(text, at: Int(tree.tokens[Int(tree.nodes[values[0]].firstToken)].start) + 3, above: folders, isOpen: text.endIndex < format.endIndex || continued.contains(node))
			case .literal, .interpolatedString:
				guard isNamed else { continue }
				let start = Int(tree.tokens[Int(tree.nodes[node].firstToken)].start), end = Int(tree.tokens[Int(tree.nodes[node].endToken) - 1].end)
				if named.contains(where: { $0.upperBound > start && $0.lowerBound < end }) { read(text: source, start..<end, file, name, isPage: false) }
			default: break
			}
		}
	}

	private static let importing = ["from", "import", "import(", "require(", "mock(", "Actual(", "glob(", "URL(", "@import", "@use", "@forward", "url("].map { Array($0.utf8) }
	private static let leftOut = [".ts", ".tsx", ".d.ts", ".js", ".jsx", ".mjs", ".vue", ".svelte", ".scss", ".sass", ".less", ".css", ".json"]

	private mutating func read(script source: [UInt8], _ file: String, _ known: Set<String>) {
		let isStyled = [".css", ".scss", ".sass", ".less", ".vue", ".svelte"].contains(where: file.hasSuffix), hasTemplate = file.hasSuffix(".vue") || file.hasSuffix(".svelte")
		let folder = LatteNavigation.folder(file), aliases = aliases.filter { Self.isInside(file, LatteNavigation.folder($0.config)) || LatteNavigation.folder($0.config).isEmpty }
		let starts = source.withUnsafeBufferPointer { bytes in
			bytes.indices.dropLast().filter { at in
				let byte = bytes[at]
				return byte == UInt8(ascii: "'") || byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "`") || isStyled && byte == UInt8(ascii: "(")
			}
		}
		for quoteAt in starts {
			let at = quoteAt + 1, quote = source[quoteAt], isQuoted = quote != UInt8(ascii: "(")
			guard Self.isRelative(source[at...], quote) || aliases.contains(where: { source[at...].starts(with: $0.prefix.utf8) }) else { continue }
			let before = source[..<(isQuoted ? at - 1 : at)].reversed().drop { $0 == UInt8(ascii: " ") }.prefix(10)
			guard Self.importing.contains(where: { before.starts(with: $0.reversed()) }) || hasTemplate && before.starts(with: "src=".utf8.reversed()) else { continue }
			let end = source[(at + 1)...].firstIndex { $0 == (isQuoted ? quote : UInt8(ascii: ")")) || $0 == UInt8(ascii: "\n") || "$?#".utf8.contains($0) } ?? source.count
			guard end < source.count, !"\n$".utf8.contains(source[end]) else { continue }
			// `import.meta.glob('./pages/*.vue')` means the folder.
			let whole = String(decoding: source[at..<end], as: UTF8.self), isGlob = whole.contains("*")
			guard let written = ScriptPaths.beforeStar(whole) else { continue }
			var found: [Reference] = []
			for alias in aliases where written.hasPrefix(alias.prefix) {
				if let target = LatteNavigation.join(alias.folder, String(written.dropFirst(alias.prefix.count))) {
					found.append(Reference(file: file, start: at, written: written, above: 0, target: target, lead: "./", alias: alias))
				}
			}
			if found.isEmpty, let target = LatteNavigation.join(folder, written) {
				found = [Reference(file: file, start: at, written: written, above: 0, target: target, lead: "./")]
			}
			// More folders may have the same name.
			if let reference = isGlob ? nil : found.lazy.compactMap({ Self.resolved($0, known) }).first {
				references.append(reference)
			} else if var reference = found.first {
				reference.isFound = isGlob
				references.append(reference)
			}
		}
	}

	/// `./x`, `../x`, `.` and `..`
	private static func isRelative(_ text: ArraySlice<UInt8>, _ quote: UInt8) -> Bool {
		let rest = text.prefix(3).drop { $0 == UInt8(ascii: ".") }
		return text.first == UInt8(ascii: ".") && rest.first.map { $0 == UInt8(ascii: "/") || $0 == quote } == true
	}

	private mutating func read(config: ScriptPaths, _ file: String, _ known: Set<String>) {
		aliases += config.aliases
		for path in config.paths {
			guard let target = LatteNavigation.join(path.base, path.written) else { continue }
			let isShort = !known.contains(target) && known.contains(target + ".json")
			references.append(Reference(file: file, start: path.start, written: path.written, above: 0, target: target + (isShort ? ".json" : ""), lead: "",
			                            cut: isShort ? ".json" : "", base: path.base))
		}
	}

	/// What a script may write for the file it means: `./row.js` for `row.ts`.
	private static let compiled = [".js": [".ts", ".tsx", ".d.ts"], ".jsx": [".tsx"], ".mjs": [".mts"], ".cjs": [".cts"]]

	/// The file it means, nil when there is none.
	private static func resolved(_ reference: Reference, _ known: Set<String>) -> Reference? {
		let path = reference.target
		func with(_ cut: String, instead: String = "") -> Reference? {
			let target = String(path.dropLast(instead.count)) + cut
			guard known.contains(target) else { return nil }
			return Reference(file: reference.file, start: reference.start, written: reference.written, above: 0, target: target, lead: reference.lead,
			                 cut: cut, instead: instead, base: reference.base, alias: reference.alias)
		}
		if let found = with("") ?? leftOut.lazy.compactMap({ with($0) }).first { return found }
		for (written, real) in compiled where path.hasSuffix(written) {
			if let found = real.lazy.compactMap({ with($0, instead: written) }).first { return found }
		}
		return leftOut.lazy.compactMap { with("/index" + $0) }.first
	}

	/// How a script writes the target after the move, and whether it means a folder.
	private static func shown(_ target: String, as reference: Reference) -> (path: String, isFolder: Bool) {
		let cut = reference.cut
		if cut.isEmpty { return (target, reference.written.hasSuffix("/") || [".", ".."].contains(reference.written)) }
		if target.hasSuffix(cut) { return (target.dropLast(cut.count) + reference.instead, cut.hasPrefix("/")) }
		if let ending = compiled[reference.instead]?.last(where: target.hasSuffix) { return (target.dropLast(ending.count) + reference.instead, false) }
		// No longer the index of a folder. Another kind of file cannot be left out any more.
		if cut.hasPrefix("/"), let ending = leftOut.first(where: cut.hasSuffix), target.hasSuffix(ending) { return (String(target.dropLast(ending.count)), false) }
		return (target, false)
	}

	private static func isWordByte(_ byte: UInt8) -> Bool { PHPCompletion.isWord(byte) || "./%@~-".utf8.contains(byte) }

	/// The paths and words in a part of a text.
	private static func words(_ source: [UInt8], _ range: Range<Int>) -> [Range<Int>] {
		source[range].split { !isWordByte($0) }.map { $0.startIndex..<$0.endIndex }
	}

	private static func places(of name: [UInt8], in source: [UInt8], _ range: Range<Int>) -> [Range<Int>] {
		LattePages.places(of: name, in: range.count == source.count ? source : Array(source[range])).compactMap { found in
			let place = found.lowerBound + range.lowerBound..<found.upperBound + range.lowerBound
			let start = source[range.lowerBound..<place.lowerBound].lastIndex { !isWordByte($0) }.map { $0 + 1 } ?? range.lowerBound
			let end = source[place.upperBound..<range.upperBound].firstIndex { !isWordByte($0) } ?? range.upperBound
			// One folder in a path of others.
			let starts = place.lowerBound == start || source[place.lowerBound - 1] == UInt8(ascii: "/"), ends = place.upperBound == end || source[place.upperBound] == UInt8(ascii: "/")
			return starts && ends ? start..<end : nil
		}
	}

	private static func stem(_ name: String) -> String {
		(leftOut.first { name.hasSuffix($0) && name.count > $0.count }).map { String(name.dropLast($0.count)) } ?? name
	}

	/// Mentions in the part of a file.
	private mutating func read(text source: [UInt8], _ range: Range<Int>, _ file: String, _ name: [UInt8], isPage: Bool) {
		let stem = isPage ? Array(Self.stem(String(decoding: name, as: UTF8.self)).utf8) : name
		for (name, ending) in stem == name ? [(name, "")] : [(name, ""), (stem, String(decoding: name.dropFirst(stem.count), as: UTF8.self))] {
			var seen: Set<Int> = []
			for word in Self.places(of: name, in: source, range) where seen.insert(word.lowerBound).inserted && LattePages.isWritten(word, in: source) {
				if let mention = mention(String(decoding: source[word], as: UTF8.self), at: word.lowerBound, in: file, ending) { mentions.append(mention) }
			}
		}
	}

	/// Nil unless the text says enough of the path to mean it.
	private func mention(_ word: String, at start: Int, in file: String, _ ending: String) -> Mention? {
		var rest = word[...], lead: Substring = ""
		if rest.hasPrefix("%"), let end = rest.dropFirst().firstIndex(of: "%") {
			lead = rest[...end]
			rest = rest[rest.index(after: end)...]
		} else if rest.hasPrefix("@/") || rest.hasPrefix("~/") {
			lead = rest.prefix(1)
			rest = rest.dropFirst()
		}
		while let skipped = ["./", "../", "/"].first(where: rest.hasPrefix) { rest = rest.dropFirst(skipped.count) }
		let own = String(path.dropLast(ending.count)).split(separator: "/"), parts = rest.split(separator: "/", omittingEmptySubsequences: false)
		guard let last = own.last else { return nil }
		for at in parts.indices where parts[at] == last && at < own.count && Array(parts[...at]) == Array(own.suffix(at + 1)) {
			// The rest of a longer name.
			if !ending.isEmpty, at + 1 < parts.count { continue }
			let base = own.dropLast(at + 1).joined(separator: "/"), isFolder = at + 1 < parts.count
			if lead.hasPrefix("%") {
				let folder = lead.dropFirst().dropLast(), known = folder == "rootDir" ? "" : folder.hasSuffix("Dir") ? String(folder.dropLast(3)) : nil
				guard LatteNavigation.name(base) == known || at > 0 else { return nil }
			} else if lead.isEmpty {
				// A single word is a path only when something follows it from the top.
				guard at > 0 || isFolder && base.isEmpty else { return nil }
			}
			let written = parts[...at].joined(separator: "/")
			return Mention(file: file, start: start + word[..<rest.startIndex].utf8.count, written: written, base: base, ending: ending)
		}
		return nil
	}

	// MARK: Change

	/// `target` is the new path relative to the project.
	func plan(to target: String) throws -> Plan {
		let parts = target.split(separator: "/", omittingEmptySubsequences: false)
		guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) }) else { throw Refusal.invalidPath }
		if target != path, Self.isInside(target, path) { throw Refusal.intoItself }
		var plan = Plan(target: target)
		if target == path { return plan }
		for reference in references {
			let file = Self.moved(reference.file, from: path, to: target), new = Self.moved(reference.target, from: path, to: target)
			guard let base = reference.base.map({ Self.moved($0, from: path, to: target) }) ?? Self.folder(reference.above, of: file) else { continue }
			let (shown, isFolder) = Self.shown(new, as: reference)
			var text = ""
			if let alias = reference.alias, let named = named(shown, by: alias, in: file, target) {
				text = named
			} else {
				if reference.alias == nil, LatteNavigation.join(base, reference.written) == shown { continue }
				text = isFolder && reference.lead != "/" ? Self.relative(folder: shown, to: base) : LatteBlocks.relative(shown, to: base)
				if reference.written.hasSuffix("/"), !text.isEmpty { text += "/" }
				if reference.lead == "/" { text = "/" + text } else if text != "..", !text.hasPrefix("../"), reference.lead == "./" || reference.written.hasPrefix("./") { text = "./" + text }
			}
			if text == reference.written { continue }
			let start = Int32(reference.start), change = Edit(range: start..<start + Int32(reference.written.utf8.count), text: text)
			guard plan.edits[reference.file]?.contains(change) != true else { continue }
			plan.edits[reference.file, default: []].append(change)
			plan.replaced.insert(reference.written.lowercased())
		}
		for mention in mentions {
			var text: String?
			if mention.base.isEmpty || target.hasPrefix(mention.base + "/") {
				text = String(target.dropFirst(mention.base.isEmpty ? 0 : mention.base.count + 1))
				if target.hasSuffix(mention.ending) { text = text.map { String($0.dropLast(mention.ending.count)) } }
			}
			let start = Int32(mention.start)
			plan.possible.append(PossibleChange(place: .init(path: mention.file, range: start..<start + Int32(mention.written.utf8.count), reason: .text), text: text))
		}
		for place in open where plan.edits[place.file]?.contains(where: { $0.range.lowerBound == place.range.lowerBound }) != true {
			plan.possible.append(PossibleChange(place: .init(path: place.file, range: Int32(place.range.lowerBound)..<Int32(place.range.upperBound), reason: .runTime), text: nil))
		}
		plan.possible.sort { ($0.text == nil ? 1 : 0, $0.place.path, $0.place.range.lowerBound) < ($1.text == nil ? 1 : 0, $1.place.path, $1.place.range.lowerBound) }
		return plan
	}

	/// `@/x` while the folder with that name has the target and its settings reach the file.
	private func named(_ target: String, by alias: ScriptPaths.Alias, in file: String, _ new: String) -> String? {
		let folder = Self.moved(alias.folder, from: path, to: new), scope = LatteNavigation.folder(Self.moved(alias.config, from: path, to: new))
		guard alias.config == path || scope.isEmpty || Self.isInside(file, scope), folder.isEmpty || Self.isInside(target, folder) else { return nil }
		return alias.prefix + target.dropFirst(folder.isEmpty ? 0 : folder.count + 1)
	}

	private static func relative(folder: String, to base: String) -> String {
		let parts = folder.split(separator: "/"), from = base.split(separator: "/"), shared = zip(parts, from).prefix { $0 == $1 }.count
		return (Array(repeating: "..", count: from.count - shared) + parts[shared...]).joined(separator: "/")
	}

	// MARK: What does not follow

	/// Files of settings that name folders.
	static func isSettings(_ file: String) -> Bool { ["composer.json", "package.json"].contains(LatteNavigation.name(file)) || ScriptPaths.isConfig(file) }

	/// How many types were where Composer looks for them by PSR-4, and no longer are.
	static func misplacedClasses(from path: String, to target: String, in files: [String], _ index: PHPIndex, _ rules: [PHPAutoload.Rule]) -> Int {
		func isFound(_ name: String, in file: String) -> Bool {
			rules.contains { rule in
				guard rule.folder.isEmpty || file.hasPrefix(rule.folder + "/"), rule.prefix.isEmpty || name.lowercased().hasPrefix(rule.prefix.lowercased() + "\\") else { return false }
				let rest = file.dropFirst(rule.folder.isEmpty ? 0 : rule.folder.count + 1).dropLast(".php".count)
				return rest == name.dropFirst(rule.prefix.isEmpty ? 0 : rule.prefix.count + 1).replacing("\\", with: "/")
			}
		}
		return files.filter { isInside($0, path) && $0.hasSuffix(".php") }.reduce(0) { count, file in
			count + index.symbols(in: file).count { [.classType, .interfaceType, .traitType, .enumType].contains($0.kind) && isFound($0.name, in: file) && !isFound($0.name, in: moved(file, from: path, to: target)) }
		}
	}

	/// Whether templates that Nette finds by the place of their presenter go somewhere else than it. Parts that code names are found by that.
	func partsConvention(_ owners: LatteOwners) -> Bool {
		let navigation = owners.navigation, named = Set(references.map(\.target))
		return navigation.files.contains { file in
			guard Self.isInside(file, path) else { return false }
			if file.hasSuffix(".latte") {
				guard navigation.owners(of: file).contains(where: { !Self.isInside($0.path, path) }) else { return false }
				return !named.contains(file) || LatteNavigation.name(file).hasPrefix("@") || owners.isFoundByName(file)
			}
			return (file.hasSuffix("Presenter.php") || file.hasSuffix("Control.php")) && navigation.templates(of: file, action: nil).contains { !Self.isInside($0, path) }
		}
	}
}
