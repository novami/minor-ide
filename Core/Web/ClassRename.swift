import Foundation

/// Renames a CSS class in the styles, pages, components and scripts of a project.
/// `plan` checks a new name. A name that nesting makes of it, as `card__title` of `&__title` in `.card`, changes with it.
nonisolated struct ClassRename: Sendable {
	/// The rule is written as `&__title` in `.card`, so its name must start with `card`.
	struct Nested: Error, Equatable { let parent: String }

	struct Edit: Equatable, Sendable {
		let range: Range<Int>
		let text: String
	}

	struct Plan: Equatable, Sendable {
		var edits: [String: [Edit]] = [:]
		/// In the order of `possible`, nil for what cannot change.
		var possible: [String?] = []
	}

	fileprivate enum Writing: Equatable { case plain, bare, shorthand, member }

	/// The whole name, written at one place.
	fileprivate struct Site {
		let path: String
		let range: Range<Int>
		let name: String
		var writing = Writing.plain
		/// The quotes that fit into the attribute.
		var quote = "'"
	}

	/// `&__title`, without the `&`.
	fileprivate struct Suffix {
		let path: String
		let range: Range<Int>
		let text: String
		var parents: [String]
	}

	let name: String
	fileprivate(set) var possible: [PossiblePlace] = []
	/// How many more there are than can be shown.
	fileprivate(set) var hidden = 0
	/// Files of packages and those made by a tool that have the class too and stay as they are.
	fileprivate(set) var unchanged: [String] = []
	fileprivate var sites: [Site] = []
	fileprivate var suffixes: [Suffix] = []
	fileprivate var possibleSites: [Site?] = []
	fileprivate var taken: Set<String> = []

	fileprivate init(_ name: String) { self.name = name }

	/// All files with a place in them.
	var files: Set<String> { Set(sites.map(\.path) + suffixes.map(\.path) + possible.map(\.path)) }

	func plan(to written: String) throws -> Plan {
		let new = written.hasPrefix(".") ? String(written.dropFirst()) : written
		guard Self.isName(new) else { throw PHPRename.Refusal.invalidName }
		guard new != name else { return Plan(possible: possible.map { _ in nil }) }
		let (names, texts) = try names(to: new)
		guard !names.contains(where: { $0.key != $0.value && names[$0.value] == nil && taken.contains($0.value) }) else { throw PHPRename.Refusal.taken }
		var plan = Plan()
		for site in sites {
			guard let new = names[site.name], new != site.name else { continue }
			plan.edits[site.path, default: []].append(Edit(range: site.range, text: Self.text(of: new, at: site) ?? new))
		}
		for (at, text) in texts { plan.edits[suffixes[at].path, default: []].append(Edit(range: suffixes[at].range, text: text)) }
		for path in plan.edits.keys { plan.edits[path]?.sort { $0.range.lowerBound < $1.range.lowerBound } }
		plan.possible = possibleSites.map { site in site.flatMap { site in names[site.name].flatMap { Self.text(of: $0, at: site) } } }
		return plan
	}

	/// The new name of each class that changes, and the new text of the suffixes that do.
	private func names(to new: String) throws -> ([String: String], [Int: String]) {
		var names = [name: new], texts: [Int: String] = [:], queue = [name]
		func set(_ old: String, _ new: String) throws {
			if let known = names[old] {
				guard known == new else { throw PHPRename.Refusal.taken }
			} else {
				names[old] = new
				queue.append(old)
			}
		}
		while let old = queue.popLast(), let new = names[old] {
			for (at, suffix) in suffixes.enumerated() {
				if suffix.parents.contains(old) { try set(old + suffix.text, new + (texts[at] ?? suffix.text)) }
				guard let parent = suffix.parents.first(where: { $0 + suffix.text == old }) else { continue }
				let base = names[parent] ?? parent
				guard new.count > base.count, new.hasPrefix(base) else { throw Nested(parent: base) }
				let text = String(new.dropFirst(base.count))
				guard text != texts[at] ?? suffix.text else { continue }
				texts[at] = text
				for other in suffix.parents { try set(other + suffix.text, (names[other] ?? other) + text) }
			}
		}
		return (names, texts)
	}

	/// What needs no backslash in a style.
	private static func isName(_ name: String) -> Bool {
		guard name.utf8.allSatisfy(StyleSheet.isName), let first = name.utf8.first(where: { $0 != UInt8(ascii: "-") }) else { return false }
		return !(0x30...0x39).contains(first)
	}

	private static func text(of name: String, at site: Site) -> String? {
		let isWord = !name.contains("-") && !ClassExpression.constants.contains(name.lowercased())
		let quoted = site.quote + name + site.quote
		switch site.writing {
		case .plain: return name
		case .bare: return isWord ? name : quoted
		// `{ open }` is the variable too.
		case .shorthand: return (isWord ? name : quoted) + ": " + site.name
		case .member: return isWord ? name : nil
		}
	}
}

nonisolated extension StyleIndex {
	/// What changes with a class named in a file. The index must have been made without a name.
	func rename(_ name: String, from path: String) throws -> ClassRename {
		let reach = reach(of: name, from: path)
		var result = ClassRename(name), made: Set<String> = []
		/// The start of names that a style puts together when it is compiled, `card-` of `&-#{$size}`.
		var starts: Set<String> = [], unchanged: Set<String> = [], hasRule = false, seen: Set<String> = []
		func isOwn(_ name: StyleSheet.Name, in sheet: Sheet, _ source: [UInt8]) -> Bool {
			!sheet.isPackage && !sheet.path.contains(".min.") && LattePages.isWritten(name.range, in: source)
		}
		for sheet in sheets {
			let isHere = reach.covers(sheet)
			if isHere || sheet.scope == nil { result.taken.formUnion(sheet.names.lazy.filter { $0.role != .extended }.map(\.name)) }
			guard isHere || sheet.isPackage else { continue }
			let found = sheet.names.filter { reach.names.contains($0.name) }
			if !found.isEmpty || !sheet.starts.isEmpty, !sheet.isPackage, let source = read(sheet.path) {
				for item in found {
					guard isOwn(item, in: sheet, source) else {
						unchanged.insert(sheet.path)
						continue
					}
					if item.role != .extended { hasRule = true }
					guard let parent = item.parent else {
						if seen.insert("\(sheet.path) \(item.range.lowerBound)").inserted { result.sites.append(.init(path: sheet.path, range: item.range, name: item.name)) }
						continue
					}
					let range = item.range.lowerBound + 1..<item.range.upperBound
					if let at = result.suffixes.firstIndex(where: { $0.path == sheet.path && $0.range == range }) {
						if !result.suffixes[at].parents.contains(parent) { result.suffixes[at].parents.append(parent) }
					} else {
						result.suffixes.append(.init(path: sheet.path, range: range, text: String(item.name.dropFirst(parent.count)), parents: [parent]))
					}
				}
				for item in sheet.starts where item.parent.map(reach.names.contains) == true || reach.names.contains(where: { $0.hasPrefix(item.name) && Self.isStart(item.name) }) {
					if item.parent != nil { starts.insert(item.name) }
					result.add(item.range, in: sheet.path, .runTime)
				}
			} else if found.contains(where: { $0.role != .extended }) {
				unchanged.insert(sheet.path)
			}
		}
		for file in files {
			guard let kind = ClassNames.Kind(path: file), reach.files?.contains(file) != false, !file.contains(".min."), let source = read(file) else { continue }
			for item in ClassNames(source, kind: kind).names {
				if item.part == .whole {
					made.insert(item.text)
					guard reach.names.contains(item.text), seen.insert("\(file) \(item.range.lowerBound)").inserted else { continue }
					guard LattePages.isWritten(item.range, in: source) else {
						unchanged.insert(file)
						continue
					}
					let site = ClassRename.Site(path: file, range: item.range, name: item.text, writing: item.isShorthand ? .shorthand : item.isBare && kind != .latte ? .bare : .plain,
					                            quote: Self.innerQuote(at: item.range.lowerBound, in: source))
					if item.isGuess { result.add(item.range, in: file, .text, site) } else { result.sites.append(site) }
				} else if starts.contains(item.text) || reach.names.contains(where: item.matches), LattePages.isWritten(item.range, in: source) {
					result.add(item.range, in: file, .runTime)
				}
			}
		}
		// Bootstrap itself has it, or only a file made by a tool.
		if !hasRule, sheets.contains(where: { unchanged.contains($0.path) }) { throw PHPRename.Refusal.outsideProject }
		guard !result.sites.isEmpty || !result.suffixes.isEmpty else { throw PHPRename.Refusal.unknown }
		readText(reach, into: &result)
		result.taken.formUnion(made)
		result.unchanged = unchanged.sorted()
		result.arrange()
		return result
	}

	private static func isStart(_ text: String) -> Bool { text.count > 2 && "-_".contains(text.last ?? " ") }

	/// Where a class means the same.
	private struct Reach {
		/// With those that nesting makes of it, and the others that such a rule makes at the same time.
		var names: Set<String>
		/// The components of a scoped style, nil for all files.
		var files: Set<String>?

		func covers(_ sheet: Sheet) -> Bool { files.map { sheet.scope?.isDisjoint(with: $0) == false } ?? true }
	}

	/// A class with a rule for all pages means the same everywhere, one of a scoped style only in the components of that style and
	/// of the others these have.
	private func reach(of name: String, from path: String) -> Reach {
		let own = Self.isStyle(path) ? sheets.first { $0.path == path }?.scope : [path]
		var reach = Reach(names: [name], files: own), isForAll = own == nil, hasRule = false
		while true {
			let before = reach
			for sheet in sheets where !sheet.isPackage {
				let named = sheet.names.filter { reach.names.contains($0.name) || $0.parent.map(reach.names.contains) == true }
				guard !named.isEmpty else { continue }
				if sheet.scope == nil || named.contains(where: \.leavesScope) { (isForAll, reach.files) = (true, nil) }
				guard reach.covers(sheet) else { continue }
				hasRule = true
				if let scope = sheet.scope { reach.files?.formUnion(scope) }
				let places = Set(named.filter { $0.parent != nil }.map(\.range))
				for item in sheet.names where item.parent != nil && places.contains(item.range) { reach.names.insert(item.name) }
			}
			if before.names == reach.names, before.files == reach.files { break }
		}
		if isForAll || hasRule { return reach }
		// Without a rule here it is a class that scripts look for. Components with their own mean another one.
		let others = sheets.filter { $0.names.contains { $0.name == name } }.compactMap(\.scope).reduce(into: Set<String>()) { $0.formUnion($1) }
		reach.files = others.isEmpty ? nil : Set(files).subtracting(others)
		return reach
	}

	/// `"` when the attribute around the place is in `'`.
	private static func innerQuote(at place: Int, in source: [UInt8]) -> String {
		let before = source[max(0, place - 1000)..<place]
		guard let equals = before.indices.last(where: { before[$0] == UInt8(ascii: "=") && $0 > before.startIndex && StyleSheet.isName(before[$0 - 1]) && $0 + 1 < place && "'\"".utf8.contains(before[$0 + 1]) })
		else { return "'" }
		return source[equals + 1] == UInt8(ascii: "'") ? "\"" : "'"
	}

	// MARK: Text

	/// Places that say the name where no class is known to be: in comments, constants, values returned from functions.
	private func readText(_ reach: Reach, into result: inout ClassRename) {
		for file in files where Self.isWanted(file) && !file.contains(".min.") {
			let isStyle = Self.isStyle(file), isHere = reach.files?.contains(file) != false
			// Tests look for classes of a component.
			var isScript = false
			if case .script? = ClassNames.Kind(path: file) { isScript = true }
			guard isHere || isScript || sheets.contains(where: { $0.path == file && reach.covers($0) }), let source = read(file) else { continue }
			for name in reach.names.sorted() {
				let isPlain = !name.contains { "-_".contains($0) }
				if isPlain, !isHere, !isStyle { continue }
				for place in LattePages.places(of: Array(name.utf8), in: source) where LattePages.isWritten(place, in: source) {
					guard let writing = Self.writing(place, in: source, isPlain: isPlain, isStyle: isStyle) else { continue }
					result.add(place, in: file, isHere ? .text : .elsewhere, .init(path: file, range: place, name: name, writing: writing))
				}
			}
		}
	}

	/// How the text could be a class, nil when it is a part of another name, an ID, variable, element or file.
	private static func writing(_ place: Range<Int>, in source: [UInt8], isPlain: Bool, isStyle: Bool) -> ClassRename.Writing? {
		let before = place.lowerBound > 0 ? source[place.lowerBound - 1] : 0x20, after = place.upperBound < source.count ? source[place.upperBound] : 0x20
		guard !StyleSheet.isName(before), !StyleSheet.isName(after), !"$#@</\\".utf8.contains(before) else { return nil }
		// `$style.title` of a style with `module`
		if source[..<(place.lowerBound - 1 < 0 ? 0 : place.lowerBound - 1)].suffix(6).elementsEqual("$style".utf8), before == UInt8(ascii: ".") { return .member }
		let next = place.upperBound + 1 < source.count ? source[place.upperBound + 1] : 0
		if after == UInt8(ascii: "."), before != UInt8(ascii: "."), PHPCompletion.isWord(next) { return nil }
		let isQuoted = "'\"`".utf8.contains(before)
		if isQuoted, place.lowerBound > 1, source[place.lowerBound - 2] == UInt8(ascii: "=") {
			// `id="x"`, not `$class='x'`.
			guard let start = source[..<(place.lowerBound - 2)].suffix(40).lastIndex(where: { $0.isASCIISpace }) else { return nil }
			guard hasClass(source[start..<place.lowerBound]) else { return nil }
		}
		// `$item['name']`
		if isQuoted, after == before, next == UInt8(ascii: "]"), place.lowerBound > 2, source[place.lowerBound - 2] == UInt8(ascii: "["),
		   PHPCompletion.isWord(source[place.lowerBound - 3]) || source[place.lowerBound - 3] == UInt8(ascii: "]") { return nil }
		guard isPlain else { return .plain }
		if isStyle { return before == UInt8(ascii: ".") ? .plain : nil }
		// `title` is a common word, so only where the line is about classes.
		return isQuoted && after == before && hasClass(LattePages.line(around: place, in: source)) ? .plain : nil
	}

	private static func hasClass(_ text: ArraySlice<UInt8>) -> Bool {
		let text = text.map { (0x41...0x5A).contains($0) ? $0 | 0x20 : $0 }
		return text.firstRange(of: Array("class".utf8)) != nil || text.firstRange(of: Array("cls".utf8)) != nil
	}
}

nonisolated private extension ClassRename {
	static var maxShown: Int { 100 }

	mutating func add(_ range: Range<Int>, in path: String, _ reason: PossiblePlace.Reason, _ site: Site? = nil) {
		possible.append(PossiblePlace(path: path, range: Int32(range.lowerBound)..<Int32(range.upperBound), reason: reason))
		possibleSites.append(site)
	}

	/// Leaves out what changes anyway, and puts what cannot change last.
	mutating func arrange() {
		var sure: [String: [Range<Int>]] = [:], seen: Set<String> = []
		for site in sites { sure[site.path, default: []].append(site.range) }
		for suffix in suffixes { sure[suffix.path, default: []].append(suffix.range) }
		let kept = zip(possible, possibleSites).filter { place, _ in
			let range = Int(place.range.lowerBound)..<Int(place.range.upperBound)
			return sure[place.path]?.contains { $0.overlaps(range) } != true && seen.insert("\(place.path) \(range.lowerBound)").inserted
		}.sorted { ($0.0.reason.isChangeable ? 0 : 1, $0.0.path, $0.0.range.lowerBound) < ($1.0.reason.isChangeable ? 0 : 1, $1.0.path, $1.0.range.lowerBound) }
		hidden = max(0, kept.count - Self.maxShown)
		possible = kept.prefix(Self.maxShown).map(\.0)
		possibleSites = kept.prefix(Self.maxShown).map(\.1)
	}
}
