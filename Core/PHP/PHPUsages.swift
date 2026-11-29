/// Finds where a name is used: a local variable inside its function, anything else in the
/// given files, wherever `PHPDefinition` resolves a name to the same declaration. Members
/// reached through unknown types, and names in strings or comments, are not found.
nonisolated public struct PHPUsages {
	public struct Usage: Equatable, Sendable {
		public let path: String
		/// Bytes of the name, without a `$` or a namespace written before it.
		public let range: Range<Int32>
	}

	fileprivate struct Target: Hashable {
		let path: String
		let start: Int32
	}

	fileprivate static let named: Set<PHPTokenKind> = [.ident, .name, .variable]

	/// Usages of the name at the byte `offset` of `source`, declarations included, in the
	/// order of the paths; empty when the name is unknown. `read` gives a file's current text.
	public static func find(at offset: Int, source: [UInt8], path: String, index: PHPIndex,
	                        files: [String], read: @escaping (String) -> [UInt8]?) -> [Usage] {
		var finder = PHPDefinition(index: index, path: path, unsaved: read, tree: PHPParser.parse(source))
		finder.parsed[path] = PHPSymbolCollector.symbols(in: finder.tree)
		let declarations = finder.find(at: offset)
		if declarations.isEmpty { return finder.localUsages(at: offset) }

		let targets = Set(declarations.map { Target(path: $0.path, start: $0.symbol.nameRange.lowerBound) })
		// Constants and properties differ in case, the other names do not.
		let exact: Set<PHPSymbol.Kind> = [.constant, .property, .classConstant, .enumCase]
		let names = declarations.map { declaration in
			let name = PHPDefinition.short(declaration.symbol.name)
			return exact.contains(declaration.symbol.kind) ? name : name.lowercased()
		}
		let wanted = Set(names)
		let needles = wanted.map { Array($0.lowercased().utf8) }

		var parsed = finder.parsed
		var result: [Usage] = []
		for file in Set(files + [path]).sorted() {
			guard let text = file == path ? source : read(file), needles.contains(where: { contains(text, $0) }) else { continue }
			let tree = file == path ? finder.tree : PHPParser.parse(text)
			var other = PHPDefinition(index: index, path: file, unsaved: read, tree: tree)
			other.parsed = parsed
			other.parsed[file] = PHPSymbolCollector.symbols(in: tree)
			result += other.usages(of: targets, named: wanted)
			parsed = other.parsed
		}
		return result
	}

	/// Whether `text` holds the lowercase `needle`, ignoring ASCII case.
	private static func contains(_ text: [UInt8], _ needle: [UInt8]) -> Bool {
		guard let first = needle.first, text.count >= needle.count else { return false }
		func lower(_ byte: UInt8) -> UInt8 { (0x41...0x5A).contains(byte) ? byte + 32 : byte }
		return (0...(text.count - needle.count)).contains { start in
			lower(text[start]) == first && needle.indices.allSatisfy { lower(text[start + $0]) == needle[$0] }
		}
	}
}

nonisolated private extension PHPDefinition {
	/// The name a token ends with, and where it is.
	func lastName(of token: PHPToken) -> (name: String, range: Range<Int32>) {
		var start = Int(token.start)
		let end = Int(token.end)
		if let slash = tree.source[start..<end].lastIndex(of: UInt8(ascii: "\\")) { start = slash + 1 }
		if start < end, tree.source[start] == UInt8(ascii: "$") { start += 1 }
		return (String(decoding: tree.source[start..<end], as: UTF8.self), Int32(start)..<token.end)
	}

	/// Tokens of this file that resolve to one of `targets`. `wanted` holds the short names
	/// to try, lowercase for names that ignore case.
	mutating func usages(of targets: Set<PHPUsages.Target>, named wanted: Set<String>) -> [PHPUsages.Usage] {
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
		var result: [PHPUsages.Usage] = []
		var applied = 0
		var current = PHPNameScope()
		for (i, token) in tree.tokens.enumerated() where PHPUsages.named.contains(token.kind) {
			let last = lastName(of: token)
			guard names.contains(last.name) || names.contains(last.name.lowercased()) else { continue }
			while applied < scopes.count, tree.nodes[scopes[applied]].firstToken <= Int32(i) {
				current.apply(scopes[applied], of: tree)
				applied += 1
			}
			scope = current
			budget = 500
			let found = resolve(token: i)
			if found.contains(where: { targets.contains(.init(path: $0.path, start: $0.symbol.nameRange.lowerBound)) }) {
				result.append(.init(path: path, range: last.range))
			}
		}
		return result
	}

	/// Every place of the local variable at `offset` within the functions that share it.
	mutating func localUsages(at offset: Int) -> [PHPUsages.Usage] {
		guard let offset = Int32(exactly: offset),
		      let token = tree.tokens.firstIndex(where: { $0.kind == .variable && $0.start <= offset && offset <= $0.end })
		else { return [] }
		locate(token)
		let variable = tree.text(of: tree.tokens[token])
		guard variable != "$this", let node = chain.last, tree.nodes[node].kind == .variable,
		      !isMemberName(node, in: chain.dropLast().last) else { return [] }
		let functions: Set<PHPNodeKind> = [.function, .method, .closure, .arrowFunction]
		// Outwards while the function around takes the variable from outside.
		var owner = 0
		for candidate in chain.reversed() where functions.contains(tree.nodes[candidate].kind) {
			if !inherits(candidate, variable) {
				owner = candidate
				break
			}
		}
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
