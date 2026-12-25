/// Removes a declaration after looking for what still uses it. Names put together at run time cannot be
/// found, so places that may mean the declaration are told apart from those that certainly do.
nonisolated public struct PHPSafeDelete: Sendable {
	public enum Refusal: Error, Equatable {
		/// The caret is not on the name in a declaration.
		case unknown
		/// A constructor parameter that is a property too.
		case promoted
		case outsideProject
	}

	/// The current name, without namespace and `$`.
	public let name: String
	public let range: Range<Int>
	/// The file declares nothing else, so it can go as a whole.
	public let isWholeFile: Bool
	/// Places that mean the declaration, outside of it.
	public let usages: [PHPUsages.Usage]
	/// Places that may mean it: accesses on unknown types, strings, configuration, overridden
	/// or overriding methods and their calls, names built at run time in the same class.
	public let possible: [PHPUsages.Usage]
	/// PHP, a framework or a test runner may call it by its name, or a package declares it too.
	public let isImplicit: Bool
	/// Another type declares the same method, property or constant, which overrides it or is overridden.
	let isInherited: Bool

	private static let types: Set<PHPNodeKind> = [.classDeclaration, .interfaceDeclaration, .traitDeclaration, .enumDeclaration]
	private static let deletable: Set<PHPNodeKind> = types.union([.function, .method, .constElement, .enumCase, .propertyElement])

	/// `files` are the project's own. `read` gives a file's current text.
	public static func prepare(at offset: Int, source: [UInt8], path: String, index: PHPIndex,
	                           files: [String], read: @escaping (String) -> [UInt8]?) throws -> PHPSafeDelete {
		let tree = PHPParser.parse(source)
		let walk = PHPExtractVariable.Walk(tree)
		var owner: PHPSymbol?
		var declared: PHPSymbol?
		for symbol in PHPSymbolCollector.symbols(in: tree) {
			for (candidate, type) in [(symbol, nil)] + symbol.members.map({ ($0, Optional(symbol)) })
			where Int(candidate.nameRange.lowerBound) <= offset && offset <= Int(candidate.nameRange.upperBound) {
				(declared, owner) = (candidate, type)
			}
		}
		guard let declared else { throw Refusal.unknown }
		guard files.contains(path) else { throw Refusal.outsideProject }
		let start = Int(declared.nameRange.lowerBound)
		func names(_ node: Int) -> Bool {
			tree.children(of: node).contains { [.name, .variable].contains(tree.nodes[$0].kind) && walk.span($0).lowerBound == start }
		}
		if tree.nodes.indices.contains(where: { tree.nodes[$0].kind == .parameter && names($0) }) { throw Refusal.promoted }
		guard let node = tree.nodes.indices.first(where: { deletable.contains(tree.nodes[$0].kind) && names($0) }) else { throw Refusal.unknown }

		let range = removal(of: node, tree, walk)
		let kind = PHPRename.kind(of: declared.kind)
		let name = PHPDefinition.short(declared.name)
		var search = Search(name: name, kind: kind, path: path, source: source, index: index, read: read)
		let target = PHPUsages.Target(path: path, start: declared.nameRange.lowerBound)
		var related: Set<PHPUsages.Target> = [target]
		var isImplicit = isCalledByName(name, kind) || !tree.children(of: node, .attributeGroup).isEmpty
		var isUnclear = false
		let isPrivate = declared.modifiers.contains(.private) && owner?.kind != .traitType
		if [.method, .property, .classConstant].contains(kind), !isPrivate {
			let code = files.filter { !PHPReading.isNEON($0) && !PHPReading.isLatte($0) }
			do {
				_ = try Hierarchy(files: code, index: index, read: read)
					.expand(&related, kind: kind, name: name, own: Set(files))
			} catch { (isImplicit, isUnclear) = (true, true) }
		}
		related.remove(target)
		let isInherited = isUnclear || !related.isEmpty
		// Nothing outside the file reaches a private member, except for the traits of its class.
		search.run(target, related: related, in: isPrivate && owner?.traits.isEmpty != false ? [path] : files)
		if let owner { search.findDynamic(in: owner.range, tree, walk) }

		let own = Int32(range.lowerBound)..<Int32(range.upperBound)
		func outside(_ found: Set<Place>) -> [PHPUsages.Usage] {
			found.filter { !($0.path == path && own.contains($0.start)) }
				.sorted { ($0.path, $0.start) < ($1.path, $1.start) }
				.map { .init(path: $0.path, range: $0.start..<$0.end) }
		}
		return PHPSafeDelete(name: name, range: range,
		                     isWholeFile: types.contains(tree.nodes[node].kind) && isAlone(node, tree),
		                     usages: outside(search.sure), possible: outside(search.possible.subtracting(search.sure)), isImplicit: isImplicit,
		                     isInherited: isInherited)
	}

	/// Called without the name being written anywhere the search could see.
	private static func isCalledByName(_ name: String, _ kind: PHPRename.Kind) -> Bool {
		switch kind {
		case .type: return name.hasSuffix("Presenter") || name.hasSuffix("Test")
		case .method:
			if name.hasPrefix("__") || name == "render" || name.hasPrefix("test") { return true }
			return ["action", "render", "handle", "createComponent", "inject"].contains { prefix in
				name.hasPrefix(prefix) && name.dropFirst(prefix.count).first?.isUppercase == true
			}
		default: return false
		}
	}

	/// Whether the file has nothing but this type and what introduces it.
	private static func isAlone(_ node: Int, _ tree: PHPSyntaxTree) -> Bool {
		var stack = tree.children(of: 0)
		while let index = stack.popLast() {
			switch tree.nodes[index].kind {
			case .namespace: stack += tree.children(of: index)
			case .block: stack += tree.children(of: index)
			case .useDeclaration, .declare, .emptyStatement, .name: continue
			default: if index != node { return false }
			}
		}
		return true
	}

	// MARK: What to remove

	private static func removal(of node: Int, _ tree: PHPSyntaxTree, _ walk: PHPExtractVariable.Walk) -> Range<Int> {
		let source = tree.source
		var whole = node
		if [.constElement, .propertyElement].contains(tree.nodes[node].kind) {
			whole = walk.parents[node]
			let elements = tree.children(of: whole, tree.nodes[node].kind)
			if elements.count > 1, let at = elements.firstIndex(of: node) {
				// One of several goes with a comma.
				return at + 1 < elements.count ? walk.span(node).lowerBound..<walk.span(elements[at + 1]).lowerBound
					: walk.span(elements[at - 1]).upperBound..<walk.span(node).upperBound
			}
		}
		var span = walk.span(whole)
		if let first = tree.tokens.firstIndex(where: { Int($0.start) == span.lowerBound }) {
			var at = first - 1
			while at >= 0, tree.tokens[at].kind == .whitespace { at -= 1 }
			if at >= 0, tree.tokens[at].kind == .docComment { span = Int(tree.tokens[at].start)..<span.upperBound }
		}
		let lines = PHPInlineVariable.removal(of: span, in: source)
		guard lines.lowerBound == 0 || source[lines.lowerBound - 1] == 10, lines.upperBound > 0, source[lines.upperBound - 1] == 10 else { return lines }
		// One of the empty lines around goes too.
		func blank(from start: Int) -> Int? {
			var at = start
			while at < source.count, [9, 13, 32].contains(source[at]) { at += 1 }
			return at < source.count && source[at] == 10 ? at + 1 : nil
		}
		if let end = blank(from: lines.upperBound) { return lines.lowerBound..<end }
		var before = lines.lowerBound - 1
		while before > 0, source[before - 1] != 10 { before -= 1 }
		if before >= 0, blank(from: before) == lines.lowerBound { return before..<lines.upperBound }
		return lines
	}

	// MARK: Search

	private struct Place: Hashable {
		let path: String
		let start: Int32
		let end: Int32
	}

	private struct Search {
		let name: String
		let kind: PHPRename.Kind
		let path: String
		let source: [UInt8]
		let index: PHPIndex
		let read: (String) -> [UInt8]?
		var sure: Set<Place> = []
		var possible: Set<Place> = []

		private var ignoresCase: Bool { [.type, .function, .method].contains(kind) }

		mutating func run(_ target: PHPUsages.Target, related: Set<PHPUsages.Target>, in files: [String]) {
			var parsed: [String: [PHPSymbol]] = [:]
			let needle = Array(name.utf8)
			for file in Set(files + [path]).sorted() {
				guard let text = file == path ? source : read(file), PHPUsages.contains(text, needle) else { continue }
				let view = PHPReading(file, text, index: index)
				var finder = PHPDefinition(index: index, path: file, unsaved: read, tree: PHPParser.parse(view.source))
				finder.parsed = parsed
				finder.parsed[file] = PHPSymbolCollector.symbols(in: finder.tree)
				finder.bound = view.latte?.bound ?? [:]
				(finder.followsTraitUsers, finder.needsAllTraitUsers) = (true, true)
				let wanted: Set<String> = [ignoresCase ? name.lowercased() : name]
				let found = finder.matches(of: [target], named: wanted, access: PHPRename.accesses(kind))
				sure.formUnion(places(view.original(found.sure.map(\.range)), file))
				possible.formUnion(places(view.original((found.mixed + found.documented).map(\.range) + found.unknownNames), file))
				if !related.isEmpty {
					let others = finder.matches(of: related, named: wanted)
					possible.formUnion(places(view.original((others.sure + others.mixed).map(\.range)), file))
				}
				parsed = finder.parsed
				if kind == .property { continue }
				if view.isPHP { findStrings(finder.tree, file) } else if view.names != nil { findWords(in: text[...], file) }
			}
		}

		private func places(_ ranges: [Range<Int32>], _ file: String) -> [Place] {
			ranges.map { Place(path: file, start: $0.lowerBound, end: $0.upperBound) }
		}

		/// Strings that are the name or end with it (`'App\Foo'`, `'Foo::bar'`), and names in `insteadof`.
		private mutating func findStrings(_ tree: PHPSyntaxTree, _ file: String) {
			for node in tree.nodes {
				guard node.firstToken < node.endToken, node.kind == .literal || node.kind == .traitAdaptation && kind == .method else { continue }
				let start = Int(tree.tokens[Int(node.firstToken)].start), end = Int(tree.tokens[Int(node.endToken) - 1].end)
				if node.kind == .traitAdaptation { findWords(in: tree.source[start..<end], file); continue }
				guard let quote = tree.source[start..<end].first, quote == 34 || quote == 39, end - start > name.utf8.count + 1 else { continue }
				let from = end - 1 - name.utf8.count
				guard matches(tree.source[from..<(end - 1)]), from == start + 1 || [58, 92].contains(tree.source[from - 1]) else { continue }
				possible.insert(Place(path: file, start: Int32(from), end: Int32(end - 1)))
			}
		}

		private mutating func findWords(in text: ArraySlice<UInt8>, _ file: String) {
			func isWord(_ byte: UInt8) -> Bool {
				byte == 95 || byte >= 0x80 || (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
			}
			var at = text.startIndex
			while at < text.endIndex {
				guard isWord(text[at]) else { at += 1; continue }
				var end = at
				while end < text.endIndex, isWord(text[end]) { end += 1 }
				if matches(text[at..<end]) { possible.insert(Place(path: file, start: Int32(at), end: Int32(end))) }
				at = end
			}
		}

		private func matches(_ bytes: ArraySlice<UInt8>) -> Bool {
			guard bytes.count == name.utf8.count else { return false }
			let text = String(decoding: bytes, as: UTF8.self)
			return ignoresCase ? text.lowercased() == name.lowercased() : text == name
		}

		/// `$this->$name()` in the class of the member may reach any of its members.
		mutating func findDynamic(in range: Range<Int32>, _ tree: PHPSyntaxTree, _ walk: PHPExtractVariable.Walk) {
			let access = PHPRename.accesses(kind)
			for index in tree.nodes.indices where access.contains(tree.nodes[index].kind) {
				let parts = tree.children(of: index)
				guard parts.count > 1, tree.nodes[parts[1]].kind != .name else { continue }
				// `Foo::$bar` is a plain name.
				if tree.nodes[index].kind == .staticPropertyFetch, tree.nodes[parts[1]].kind == .variable { continue }
				let span = walk.span(parts[1])
				guard !span.isEmpty, range.contains(Int32(span.lowerBound)) else { continue }
				possible.insert(Place(path: path, start: Int32(span.lowerBound), end: Int32(span.upperBound)))
			}
		}
	}
}
