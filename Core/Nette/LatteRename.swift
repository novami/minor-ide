import Foundation

/// Renames a block, snippet, filter or file of a Latte template with the places that use it. `plan` checks a new name.
nonisolated struct LatteRename: Sendable {
	enum Kind: Equatable, Sendable { case block, snippet, filter, file }

	struct Plan: Equatable, Sendable {
		let name: String
		let edits: [String: [Range<Int32>]]
		let moves: [String: String]
	}

	let kind: Kind
	/// The current name, of a file without its folder.
	let name: String
	fileprivate(set) var places: [String: [Range<Int32>]] = [:]
	/// Places with the same name that may or may not mean it. They stay as they are.
	fileprivate(set) var uncertain = 0
	/// Whether Nette looks for the file by its name.
	fileprivate(set) var isConvention = false
	/// Names that would collide, those of filters in lowercase.
	fileprivate(set) var taken: Set<String> = []
	fileprivate(set) var file: String?

	fileprivate init(_ kind: Kind, _ name: String) {
		self.kind = kind
		self.name = name
	}

	func plan(to newName: String) throws -> Plan {
		var new = newName
		guard kind == .file, let file else {
			let word = kind == .filter ? new : new.replacing("-", with: "_")
			guard PHPRename.isIdentifier(word), kind != .block || !LatteBlocks.reserved.contains(new) else { throw PHPRename.Refusal.invalidName }
			let compared = kind == .filter ? new.lowercased() : new, own = kind == .filter ? name.lowercased() : name
			if compared != own, taken.contains(compared) { throw PHPRename.Refusal.taken }
			return Plan(name: new, edits: new == name ? [:] : places, moves: [:])
		}
		if !new.hasSuffix(".latte") { new += ".latte" }
		guard new != ".latte", new.utf8.allSatisfy({ PHPCompletion.isWord($0) || "@.-".utf8.contains($0) }) else { throw PHPRename.Refusal.invalidName }
		let folder = LatteNavigation.folder(file), target = folder.isEmpty ? new : folder + "/" + new
		if new == name { return Plan(name: new, edits: [:], moves: [:]) }
		// A change of case names the same file on most disks.
		if taken.contains(target.lowercased()), target.lowercased() != file.lowercased() { throw PHPRename.Refusal.taken }
		return Plan(name: new, edits: places, moves: [file: target])
	}

	fileprivate mutating func add(_ range: Range<Int>, in path: String) {
		let range = Int32(range.lowerBound)..<Int32(range.upperBound)
		if places[path]?.contains(range) != true { places[path, default: []].append(range) }
	}
}

/// Finds what is renamed at a place and everything that means it.
nonisolated final class LatteRenaming {
	/// Blocks live in a template or in one `{embed}` of it.
	private struct Scope: Hashable {
		let path: String
		/// Where the `{embed}` starts, -1 for the template.
		var embed = -1
	}

	private struct Site {
		let name: String
		let range: Range<Int>
		let isSnippet: Bool
		/// Whose block it is, which may be in another file than the place.
		let scope: Scope
		let file: String
	}

	private struct Content {
		var sites: [Site] = []
		var parents: [Scope: Set<Scope>] = [:]
		/// Places whose name is made when the template runs.
		var dynamic = 0
	}

	private static let conditions: Set<String> = ["if", "ifset", "elseif", "elseifset"]
	private static let makers: Set<String> = ["block", "define", "snippet"]

	private let owners: LatteOwners
	private var navigation: LatteNavigation { owners.navigation }
	private lazy var templates = navigation.files.filter { $0.hasSuffix(".latte") }.sorted()
	private var contents: [String: Content] = [:]
	private var ancestors: [Scope: Set<Scope>] = [:]

	init(owners: LatteOwners) { self.owners = owners }

	/// Nil when the place names nothing of a template.
	func prepare(at offset: Int, source: [UInt8], path: String) throws -> LatteRename? {
		if path.hasSuffix(".latte") {
			if let site = content(of: path).sites.first(where: { $0.range.lowerBound <= offset && offset <= $0.range.upperBound }) { return rename(site) }
			if let tag = owners.template(path)?.template.tags.first(where: { $0.range.contains(offset) }),
			   let written = LatteBlocks.inclusion(tag, source)?.file, written.range.lowerBound <= offset, offset <= written.range.upperBound {
				return navigation.file(written.text, from: path).map(rename(file:))
			}
			guard let filter = LatteFilters.name(at: offset, in: source) else { return nil }
			return try rename(filter: filter)
		}
		guard path.hasSuffix(".php") || PHPReading.isNEON(path) else { return nil }
		if PHPUsages.contains(source, Array("addFilter".utf8)) || PHPUsages.contains(source, Array("getFilters".utf8)) || PHPUsages.contains(source, Array("TemplateFilter".utf8)),
		   let filter = LatteFilters(owners: owners).own().first(where: { filter in
		   	filter.place.path == path && filter.place.symbol.nameRange.lowerBound <= Int32(offset) && Int32(offset) <= filter.place.symbol.nameRange.upperBound
		   }) { return try rename(filter: filter.name) }
		guard path.hasSuffix(".php"), PHPUsages.contains(source, Array(".latte".utf8)) else { return nil }
		return owners.finder(path)?.template(namedAt: offset, navigation.files).map(rename(file:))
	}

	// MARK: Files

	func rename(file: String) -> LatteRename {
		let name = LatteNavigation.name(file), bytes = Array(name.utf8)
		var result = LatteRename(.file, name)
		result.file = file
		result.taken = Set(navigation.files.map { $0.lowercased() })
		for path in navigation.files.sorted() {
			guard let source = navigation.read(path), PHPUsages.contains(source, bytes) else { continue }
			if path.hasSuffix(".latte") {
				for tag in owners.template(path)?.template.tags ?? [] where !tag.closing && LatteOwners.inclusions.contains(tag.name) {
					if let written = LatteBlocks.inclusion(tag, source)?.file {
						if navigation.file(written.text, from: path) == file { result.add(written.range.upperBound - bytes.count..<written.range.upperBound, in: path) }
					} else if Self.occurrences(of: bytes, in: source, tag.arguments).first != nil {
						result.uncertain += 1
					}
				}
			} else if path.hasSuffix(".php"), let finder = owners.finder(path) {
				for node in finder.tree.nodes.indices where [.literal, .interpolatedString].contains(finder.tree.nodes[node].kind) {
					let token = finder.tree.nodes[node], from = Int(finder.tree.tokens[Int(token.firstToken)].start), to = Int(finder.tree.tokens[Int(token.endToken) - 1].end)
					guard let place = Self.occurrences(of: bytes, in: source, from..<to).last else { continue }
					if finder.template(namedAt: place.lowerBound, navigation.files) == file { result.add(place, in: path) } else { result.uncertain += 1 }
				}
			} else if PHPReading.isNEON(path) {
				result.uncertain += Self.occurrences(of: bytes, in: source, source.indices).count
			}
		}
		// A part that others include may lie beside the templates of actions.
		result.isConvention = name.hasPrefix("@") || owners.isFoundByName(file) || result.places.isEmpty && !navigation.owners(of: file).isEmpty
		return result
	}

	/// Where the bytes stand as a whole name.
	private static func occurrences(of name: [UInt8], in source: [UInt8], _ range: Range<Int>) -> [Range<Int>] {
		func isName(_ at: Int) -> Bool { range.contains(at) && (PHPCompletion.isWord(source[at]) || "@.-".utf8.contains(source[at])) }
		var result: [Range<Int>] = [], start = range.lowerBound
		while let found = source[start..<range.upperBound].firstRange(of: name) {
			if !isName(found.lowerBound - 1), !isName(found.upperBound) { result.append(found) }
			start = found.upperBound
		}
		return result
	}

	// MARK: Filters

	private func rename(filter written: String) throws -> LatteRename {
		let filters = LatteFilters(owners: owners), all = filters.own(), lowered = written.lowercased()
		let own = all.filter { $0.name.lowercased() == lowered }
		guard let first = own.first else { throw PHPRename.Refusal.outsideProject }
		var result = LatteRename(.filter, first.name)
		result.taken = Set(all.map { $0.name.lowercased() }).union(LatteFilters.builtIn)
		for filter in own {
			let range = filter.place.symbol.nameRange
			result.add(Int(range.lowerBound)..<Int(range.upperBound), in: filter.place.path)
			// A method named by its attribute is also called by its name.
			guard filter.isMethod, let source = navigation.read(filter.place.path) else { continue }
			let method = try PHPRename.prepare(at: Int(range.lowerBound), source: source, path: filter.place.path, index: navigation.index, files: navigation.files.sorted(), read: navigation.read)
			for (path, ranges) in method.places { for range in ranges { result.add(Int(range.lowerBound)..<Int(range.upperBound), in: path) } }
			result.uncertain += method.uncertain
		}
		let name = Array(first.name.utf8)
		for path in templates {
			guard let source = navigation.read(path), Self.contains(source, ignoringCase: lowered) else { continue }
			for range in LatteCode(template: source, index: navigation.index).filters(named: lowered) { result.add(range, in: path) }
		}
		for path in navigation.files.sorted() where path.hasSuffix(".php") {
			guard let source = navigation.read(path), PHPUsages.contains(source, Array("invokeFilter".utf8)), PHPUsages.contains(source, name), let finder = owners.finder(path) else { continue }
			for call in finder.tree.nodes.indices where finder.tree.nodes[call].kind == .methodCall && finder.memberName(of: call)?.text == "invokeFilter" {
				guard let value = finder.values(of: call).first, finder.key(value)?.lowercased() == lowered else { continue }
				let place = finder.place(of: first.name, at: value)
				result.add(Int(place.lowerBound)..<Int(place.upperBound), in: path)
			}
		}
		return result
	}

	private static func contains(_ source: [UInt8], ignoringCase lowered: String) -> Bool {
		PHPUsages.contains(source.map { (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains($0) ? $0 | 0x20 : $0 }, Array(lowered.utf8))
	}

	// MARK: Blocks

	private func rename(_ site: Site) -> LatteRename {
		var result = LatteRename(site.isSnippet ? .snippet : .block, site.name)
		let all = templates.flatMap { content(of: $0).sites }.filter { $0.isSnippet == site.isSnippet }
		let same = Dictionary(grouping: all.filter { $0.name == site.name }, by: \.scope)
		// Two templates mean the same block when one takes its blocks from the other and both name it.
		var family: Set<Scope> = [site.scope], queue = [site.scope]
		while let scope = queue.popLast() {
			for other in same.keys where !family.contains(other) && isRelated(scope, other) {
				family.insert(other)
				queue.append(other)
			}
		}
		let files = Set(family.map(\.path))
		for scope in family {
			for place in same[scope] ?? [] { result.add(place.range, in: place.file) }
		}
		result.uncertain += files.reduce(0) { $0 + content(of: $1).dynamic }
		result.taken = Set(all.filter { other in family.contains { $0 == other.scope || isRelated($0, other.scope) } }.map(\.name))
		if site.isSnippet { readSnippet(files, same, family, into: &result) } else { readRenders(files, into: &result) }
		return result
	}

	private func isRelated(_ one: Scope, _ other: Scope) -> Bool { ancestors(of: one).contains(other) || ancestors(of: other).contains(one) }

	private func ancestors(of scope: Scope) -> Set<Scope> {
		if let known = ancestors[scope] { return known }
		var result: Set<Scope> = [], queue = [scope]
		while let next = queue.popLast() {
			for parent in content(of: next.path).parents[next] ?? [] where result.insert(parent).inserted { queue.append(parent) }
		}
		ancestors[scope] = result
		return result
	}

	/// `$this->redrawControl('name')` in the code behind the templates.
	private func readSnippet(_ files: Set<String>, _ same: [Scope: [Site]], _ family: Set<Scope>, into result: inout LatteRename) {
		let name = result.name
		func code(_ template: String) -> Set<String> {
			Set(owners.owners(of: template).owners.flatMap { owners.classes(in: $0.path) }.map(\.path))
		}
		let own = files.reduce(into: Set<String>()) { $0.formUnion(code($1)) }
		var used: Set<String> = []
		for path in navigation.files.sorted() where path.hasSuffix(".php") {
			guard let source = navigation.read(path), PHPUsages.contains(source, Array("redrawControl".utf8)), PHPUsages.contains(source, Array(name.utf8)), let finder = owners.finder(path) else { continue }
			for call in finder.tree.nodes.indices where finder.tree.nodes[call].kind == .methodCall && ["redrawControl", "isControlInvalid"].contains(finder.memberName(of: call)?.text) {
				guard let value = finder.values(of: call).first, finder.key(value) == name else { continue }
				if own.contains(path), finder.tree.children(of: call).first.map(finder.tree.text(of:)) == "$this" {
					let place = finder.place(of: name, at: value)
					result.add(Int(place.lowerBound)..<Int(place.upperBound), in: path)
					used.insert(path)
				} else {
					result.uncertain += 1
				}
			}
		}
		// Other templates of the same code may have a snippet of the name.
		guard !used.isEmpty else { return }
		for (scope, sites) in same where !family.contains(scope) && !code(scope.path).isDisjoint(with: used) { result.uncertain += sites.count }
	}

	/// The third argument of `renderToString()` names a block.
	private func readRenders(_ files: Set<String>, into result: inout LatteRename) {
		let name = result.name
		for path in navigation.files.sorted() where path.hasSuffix(".php") {
			guard let source = navigation.read(path), PHPUsages.contains(source, Array("->render".utf8)), PHPUsages.contains(source, Array(name.utf8)), let finder = owners.finder(path) else { continue }
			let rendered = finder.renders(of: navigation.files)
			for call in finder.tree.nodes.indices where finder.tree.nodes[call].kind == .methodCall {
				let values = finder.values(of: call)
				guard values.count > 2, let called = finder.memberName(of: call), ["render", "renderToString"].contains(called.text), finder.key(values[2]) == name else { continue }
				let at = Int(finder.tree.tokens[Int(finder.tree.nodes[called.node].firstToken)].start)
				if let template = rendered.first(where: { $0.render.place.lowerBound == at })?.template {
					guard files.contains(template) else { continue }
					let place = finder.place(of: name, at: values[2])
					result.add(Int(place.lowerBound)..<Int(place.upperBound), in: path)
				} else {
					result.uncertain += 1
				}
			}
		}
	}

	// MARK: Templates

	private func content(of path: String) -> Content {
		if let known = contents[path] { return known }
		var result = Content()
		contents[path] = result
		guard let (source, template) = owners.template(path) else { return result }
		let main = Scope(path: path), embeds = template.ranges(of: "embed", end: source.count).sorted { $0.count < $1.count }
		func scope(at: Int) -> Scope { embeds.first { $0.lowerBound < at && at < $0.upperBound }.map { Scope(path: path, embed: $0.lowerBound) } ?? main }
		func add(_ word: LatteNavigation.Word, _ isSnippet: Bool, _ scope: Scope) {
			result.sites.append(Site(name: word.text, range: word.range, isSnippet: isSnippet, scope: scope, file: path))
		}
		/// The name after `{block`, `{/block` or in `n:block`.
		func made(_ kind: String, _ range: Range<Int>, _ scope: Scope) {
			var words = LatteNavigation.words(source[range])
			if words.count > 1, !words[0].quoted, words[0].text == "local" { words.removeFirst() }
			guard let first = words.first, !first.text.hasPrefix("|") else { return }
			if let name = LatteBlocks.literal(first, before: words.dropFirst().first) { add(name.withoutHash, kind == "snippet", scope) } else { result.dynamic += 1 }
		}
		func asked(_ range: Range<Int>, isSet: Bool, _ scope: Scope) {
			for word in LatteBlocks.asked(in: source, range, isSet: isSet) { add(word, false, scope) }
		}
		var hasLayout = false
		for tag in template.tags {
			let around = scope(at: tag.range.lowerBound)
			if Self.makers.contains(tag.name) {
				made(tag.name, tag.arguments, around)
			} else if !tag.closing, Self.conditions.contains(tag.name) {
				asked(tag.arguments, isSet: tag.name.hasSuffix("ifset"), around)
			} else if let inclusion = LatteBlocks.inclusion(tag, source) {
				let file = inclusion.file.flatMap { navigation.file($0.text, from: path) }.map { Scope(path: $0) }
				if let block = inclusion.block {
					if inclusion.file == nil, !inclusion.isDynamic { add(block, false, around) } else if let file { add(block, false, file) } else { result.dynamic += 1 }
				} else if inclusion.isDynamic, tag.name == "include" {
					// A variable names a file more often than a block, one that ends as a file does always.
					if !source[tag.arguments].contains(UInt8(ascii: ".")) { result.dynamic += 1 }
				} else if inclusion.sharesBlocks, let file {
					let child = tag.name == "embed" ? Scope(path: path, embed: tag.range.lowerBound) : around
					result.parents[child, default: []].insert(file)
				}
				if ["layout", "extends"].contains(tag.name), !inclusion.isDynamic, source[tag.arguments].trimmingPrefix(while: \.isASCIISpace) != Array("auto".utf8)[...] { hasLayout = true }
			}
		}
		for attribute in template.attributes {
			let name = attribute.name.split(separator: "-").last.map(String.init) ?? "", around = scope(at: attribute.value.lowerBound)
			if Self.makers.contains(name) { made(name, attribute.value, around) }
			if Self.conditions.contains(name) { asked(attribute.value, isSet: name.hasSuffix("ifset"), around) }
		}
		// Presenters look for the layout in the folders above.
		if !hasLayout {
			for layout in templates where layout != path && LatteNavigation.name(layout).hasPrefix("@") {
				var folder = LatteNavigation.folder(layout)
				if LatteNavigation.name(folder) == "templates" { folder = LatteNavigation.folder(folder) }
				if folder.isEmpty || path.hasPrefix(folder + "/") { result.parents[main, default: []].insert(Scope(path: layout)) }
			}
		}
		contents[path] = result
		return result
	}
}
