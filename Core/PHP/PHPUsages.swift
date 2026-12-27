import Darwin

/// Finds where a name is used: a local variable inside its function, anything else in the
/// given PHP, NEON and Latte files, wherever `PHPDefinition` resolves a name to the same declaration.
/// Members reached through unknown types, and names in strings or comments, are not found.
nonisolated public struct PHPUsages {
	public struct Usage: Equatable, Sendable {
		public let path: String
		/// Bytes of the name, without a `$` or a namespace written before it.
		public let range: Range<Int32>
	}

	/// A declaration, by where its name starts.
	struct Target: Hashable {
		let path: String
		let start: Int32
	}

	static let named: Set<PHPTokenKind> = [.ident, .name, .variable]

	/// Usages of the name at the byte `offset` of `source`, declarations included, in the
	/// order of the paths. Empty when the name is unknown. `read` gives a file's current text.
	public static func find(at offset: Int, source: [UInt8], path: String, index: PHPIndex,
	                        files: [String], read: @escaping (String) -> [UInt8]?) -> [Usage] {
		let reading = PHPReading(path, source, index: index)
		var finder = PHPDefinition(index: index, path: path, unsaved: read, tree: PHPParser.parse(reading.source))
		finder.parsed[path] = PHPSymbolCollector.symbols(in: finder.tree)
		finder.bound = reading.latte?.bound ?? [:]
		(finder.followsTraitUsers, finder.needsAllTraitUsers) = (true, true)
		let offsets = reading.offsets(of: offset)
		let declarations = offsets.lazy.map { finder.find(at: $0) }.first { !$0.isEmpty } ?? []
		if declarations.isEmpty {
			guard reading.names == nil else { return [] }
			return finder.localScope(at: offset).map { finder.localUsages(of: $0) } ?? []
		}

		let targets = Set(declarations.map { Target(path: $0.path, start: $0.symbol.nameRange.lowerBound) })
		// Constants and properties differ in case, the other names do not.
		let exact: Set<PHPSymbol.Kind> = [.constant, .property, .classConstant, .enumCase]
		let names = declarations.map { declaration in
			let name = PHPDefinition.short(declaration.symbol.name)
			return exact.contains(declaration.symbol.kind) ? name : name.lowercased()
		}
		let wanted = Set(names)
		let needles = declarations.map { Array(PHPDefinition.short($0.symbol.name).utf8) }

		var parsed = finder.parsed
		var result: [Usage] = []
		for file in Set(files + [path]).sorted() {
			guard let text = file == path ? source : read(file), needles.contains(where: { contains(text, $0) }) else { continue }
			let view = file == path ? reading : PHPReading(file, text, index: index)
			let tree = file == path ? finder.tree : PHPParser.parse(view.source)
			var other = PHPDefinition(index: index, path: file, unsaved: read, tree: tree)
			other.parsed = parsed
			other.parsed[file] = PHPSymbolCollector.symbols(in: tree)
			other.bound = view.latte?.bound ?? [:]
			(other.followsTraitUsers, other.needsAllTraitUsers) = (true, true)
			let matches = other.matches(of: targets, named: wanted)
			result += view.original((matches.sure + matches.mixed + matches.documented).map(\.range)).map { Usage(path: file, range: $0) }
			parsed = other.parsed
		}
		return result
	}

	/// Whether `text` holds `needle`, ignoring ASCII case (as PHP does).
	static func contains(_ text: [UInt8], _ needle: [UInt8]) -> Bool {
		guard !needle.isEmpty, text.count >= needle.count else { return false }
		func lower(_ byte: UInt8) -> UInt8 { byte >= 0x41 && byte <= 0x5A ? byte | 0x20 : byte }
		let wanted = needle.map(lower), last = text.count - wanted.count
		// The system looks for one byte of the name, best for one that code has few of.
		let at = wanted.firstIndex { !commonLetters.contains($0) } ?? 0, small = wanted[at]
		let isLetter = small >= 0x61 && small <= 0x7A
		return text.withUnsafeBufferPointer { text in
			wanted.withUnsafeBufferPointer { wanted in
				guard let base = text.baseAddress else { return false }
				func next(_ byte: UInt8, _ from: Int) -> Int {
					guard from <= last + at, let found = memchr(base + from, Int32(byte), last + at + 1 - from) else { return .max }
					return UnsafeRawPointer(found) - UnsafeRawPointer(base)
				}
				var low = next(small, at), high = isLetter ? next(small & 0xDF, at) : .max
				while min(low, high) != .max {
					let place = min(low, high), start = place - at
					var i = 0
					while i < wanted.count, lower(text[start + i]) == wanted[i] { i += 1 }
					if i == wanted.count { return true }
					if place == low { low = next(small, place + 1) } else { high = next(small & 0xDF, place + 1) }
				}
				return false
			}
		}
	}

	private static let commonLetters = Set("etaoinsrlcdup".utf8)

	/// Whether `text` may hold one of the names. Many of them are looked up by the words of the text, which it is read for only once.
	static func contains(_ text: [UInt8], anyOf names: Set<String>) -> Bool {
		if names.count < 4 { return names.contains { contains(text, Array($0.utf8)) } }
		let lengths = Set(names.map(\.utf8.count)), wanted = Set(names.map { $0.lowercased() })
		return text.split { !PHPCompletion.isWord($0) && $0 < 0x80 }.contains { lengths.contains($0.count) && wanted.contains(String(decoding: $0, as: UTF8.self).lowercased()) }
	}
}

nonisolated extension PHPDefinition {
	/// The names of a file that mean one of the wanted declarations.
	struct Matches {
		var sure: [PHPUsages.Usage] = []
		/// It may be one of them or something else.
		var mixed: [PHPUsages.Usage] = []
		/// Classes and members in the tags of doc comments.
		var documented: [PHPUsages.Usage] = []
		/// Accesses of the wanted kind whose target is unknown.
		var unknown = 0
		/// Where those accesses name the member.
		var unknownNames: [Range<Int32>] = []
	}

	/// A local variable and the node whose body it lives in.
	struct LocalScope {
		let variable: String
		let owner: Int
	}

	/// The name a token ends with, and where it is.
	func lastName(of token: PHPToken) -> (name: String, range: Range<Int32>) {
		var start = Int(token.start)
		let end = Int(token.end)
		if let slash = tree.source[start..<end].lastIndex(of: UInt8(ascii: "\\")) { start = slash + 1 }
		if start < end, tree.source[start] == UInt8(ascii: "$") { start += 1 }
		return (String(decoding: tree.source[start..<end], as: UTF8.self), Int32(start)..<token.end)
	}

	/// Tokens of this file that resolve to one of `targets`. `wanted` holds the short names
	/// to try, lowercase for names that ignore case. `access` the nodes to count as unknown.
	mutating func matches(of targets: Set<PHPUsages.Target>, named wanted: Set<String>,
	                      access: Set<PHPNodeKind> = []) -> Matches {
		var names = wanted
		var scopes: [Int] = []
		var stack = [0]
		while let node = stack.popLast() {
			let kind = tree.nodes[node].kind
			if kind == .namespace || kind == .useDeclaration { scopes.append(node) }
			// `use Lib\Name as Alias` makes the alias another name to look for.
			if kind == .useClause {
				let written = tree.children(of: node, .name)
				if written.count > 1, wanted.contains(PHPDefinition.short(tree.text(of: written[0])).lowercased()) {
					names.insert(tree.text(of: written[1]).lowercased())
				}
			}
			stack.append(contentsOf: tree.children(of: node).reversed())
		}
		var result = Matches()
		var hidden: Set<String>?
		var applied = 0
		var current = PHPNameScope()
		for (i, token) in tree.tokens.enumerated() where PHPUsages.named.contains(token.kind) || token.kind == .docComment {
			let last = lastName(of: token)
			var documented: [PHPDocComment.Place] = [], references: [PHPDocComment.Reference] = []
			if token.kind == .docComment {
				(documented, references) = places(named: names, in: token)
				if !documented.isEmpty, hidden == nil { hidden = declaredInComments() }
				documented.removeAll { hidden?.contains($0.name) == true }
				guard !documented.isEmpty || !references.isEmpty else { continue }
			} else {
				guard names.contains(last.name) || names.contains(last.name.lowercased()) else { continue }
			}
			while applied < scopes.count, tree.nodes[scopes[applied]].firstToken <= Int32(i) {
				current.apply(scopes[applied], of: tree)
				applied += 1
			}
			scope = current
			for place in documented where lookup([scope.resolveClass(place.name)]).contains(where: { targets.contains(.init(path: $0.path, start: $0.symbol.nameRange.lowerBound)) }) {
				let end = token.start + Int32(place.offset + place.name.utf8.count)
				result.documented.append(.init(path: path, range: end - Int32(Self.short(place.name).utf8.count)..<end))
			}
			for reference in references {
				let found = declarations(of: reference, inComment: i)
				guard !found.isEmpty, found.allSatisfy({ targets.contains(.init(path: $0.path, start: $0.symbol.nameRange.lowerBound)) }) else { continue }
				let start = token.start + Int32(reference.name.offset)
				result.documented.append(.init(path: path, range: start..<start + Int32(reference.name.name.utf8.count)))
			}
			if token.kind == .docComment { continue }
			budget = 500
			let found = resolve(token: i)
			if found.isEmpty {
				if isAccess(of: access) {
					result.unknown += 1
					result.unknownNames.append(last.range)
				}
				continue
			}
			let wantedOnes = found.count { targets.contains(.init(path: $0.path, start: $0.symbol.nameRange.lowerBound)) }
			if wantedOnes == found.count {
				result.sure.append(.init(path: path, range: last.range))
			} else if wantedOnes > 0 {
				result.mixed.append(.init(path: path, range: last.range))
			}
		}
		return result
	}

	/// The classes and members with one of the names in the tags of a doc comment.
	private func places(named names: Set<String>, in token: PHPToken) -> ([PHPDocComment.Place], [PHPDocComment.Reference]) {
		let bytes = Array(tree.source[Int(token.start)..<Int(token.end)])
		guard bytes.contains(UInt8(ascii: "@")), PHPUsages.contains(bytes, anyOf: names) else { return ([], []) }
		let comment = PHPDocComment(tree.text(of: token), records: true)
		return (comment.places.types.filter { names.contains(Self.short($0.name).lowercased()) },
		        comment.references.filter { names.contains($0.name.name) || names.contains($0.name.name.lowercased()) })
	}

	/// What a tag of the doc comment at the token names. `scope` must be the one in effect there.
	private mutating func declarations(of reference: PHPDocComment.Reference, inComment token: Int) -> [PHPIndex.Declaration] {
		locate(token)
		// The comment of a class stands before it.
		let types: Set<PHPNodeKind> = [.classDeclaration, .interfaceDeclaration, .traitDeclaration, .enumDeclaration]
		if enclosingType() == nil, let type = tree.nodes.indices.first(where: {
			types.contains(tree.nodes[$0].kind) && Int(tree.nodes[$0].firstToken) > token && tree.docComment(before: Int(tree.nodes[$0].firstToken)) == token
		}) { chain = [0, type] }
		let name = reference.name.name
		guard let owner = reference.owner else {
			let found = enclosingType().map { search(name, [.method], in: [(path, $0)]) } ?? []
			return found.isEmpty ? functions(name) : found
		}
		let classes = lookup(classNames(owner))
		switch reference.kind {
		case .method: return search(name, [.method], in: classes)
		case .property: return search(name, [.property], in: classes)
		case .constant:
			let found = search(name, [.classConstant, .enumCase], in: classes)
			// `@see Foo::bar` without brackets.
			return found.isEmpty ? search(name, [.method], in: classes) : found
		}
	}

	/// Templates and aliases the comments of the file declare. One with the name of a class hides it.
	private func declaredInComments() -> Set<String> {
		var result: Set<String> = []
		for token in tree.tokens where token.kind == .docComment {
			let text = tree.text(of: token)
			guard text.contains("@template") || text.contains("-type") || text.contains("-template") else { continue }
			let documentation = PHPDocComment(text)
			result.formUnion(documentation.templates.map(\.name) + documentation.aliases.map(\.name))
		}
		return result
	}

	/// Whether the located name is the member written in one of these accesses.
	private func isAccess(of kinds: Set<PHPNodeKind>) -> Bool {
		guard let node = chain.last, chain.count > 1 else { return false }
		let parent = chain[chain.count - 2]
		let kind = tree.nodes[parent].kind
		guard kinds.contains(kind), tree.children(of: parent).first != node else { return false }
		// `$object->$name` names a variable, not the member.
		return kind == .staticPropertyFetch || tree.nodes[node].kind == .name
	}

	/// The local variable at `offset`.
	mutating func localScope(at offset: Int) -> LocalScope? {
		guard let offset = Int32(exactly: offset),
		      let token = tree.tokens.firstIndex(where: { $0.kind == .variable && $0.start <= offset && offset <= $0.end })
		else { return nil }
		locate(token)
		let variable = tree.text(of: tree.tokens[token])
		guard variable != "$this", let node = chain.last, tree.nodes[node].kind == .variable,
		      !isMemberName(node, in: chain.dropLast().last) else { return nil }
		// Outwards while the function around takes the variable from outside.
		let owner = chain.reversed().first { Self.functions.contains(tree.nodes[$0].kind) && !inherits($0, variable) }
		return LocalScope(variable: variable, owner: owner ?? 0)
	}

	private static var functions: Set<PHPNodeKind> { [.function, .method, .closure, .arrowFunction] }

	/// Every place of a local variable within the functions that share it.
	func localUsages(of local: LocalScope) -> [PHPUsages.Usage] {
		let variable = local.variable, owner = local.owner, functions = Self.functions
		var result: [PHPUsages.Usage] = []
		var stack = [(node: owner, parent: Int?.none)]
		while let (current, parent) = stack.popLast() {
			let kind = tree.nodes[current].kind
			if current != owner, kind == .classBody || functions.contains(kind) && !inherits(current, variable) { continue }
			if kind == .variable, tree.text(of: current) == variable, !isMemberName(current, in: parent) {
				let found = tree.tokens[Int(tree.nodes[current].firstToken)]
				result.append(.init(path: path, range: lastName(of: found).range))
			}
			stack.append(contentsOf: tree.children(of: current).reversed().map { ($0, current) })
		}
		return result
	}

	/// `Foo::$name` and property declarations are no local variables.
	private func isMemberName(_ node: Int, in parent: Int?) -> Bool {
		guard let parent else { return false }
		switch tree.nodes[parent].kind {
		case .staticPropertyFetch: return tree.children(of: parent).first != node
		case .propertyElement: return true
		default: return false
		}
	}

	/// Closures take outer variables by `use`, arrow functions all but their parameters.
	private func inherits(_ function: Int, _ variable: String) -> Bool {
		switch tree.nodes[function].kind {
		case .closure:
			return tree.child(function, .closureUse).map { clause in
				tree.children(of: clause).contains { tree.text(of: $0).drop { $0 == "&" || $0 == " " } == variable }
			} == true
		case .arrowFunction:
			let parameters = tree.child(function, .parameterList).map { tree.children(of: $0, .parameter) } ?? []
			return !parameters.contains { tree.child($0, .variable).map { tree.text(of: $0) } == variable }
		default:
			return false
		}
	}
}
