/// A problem of valid PHP code found with the help of the index: an import nothing uses, or a
/// class or function declared nowhere. Constants are not reported, as `define()` is not indexed.
nonisolated public struct PHPInspection: Equatable, Sendable {
	public enum Kind: Equatable, Sendable {
		case unusedImport, unknownClass, unknownFunction
		/// See `PHPMemberInspector`.
		case unknownMethod, unknownProperty, missingArguments, extraArguments, unusedVariable, unusedPrivate
		case unknownConstant, missingValue, partialValue, wrongArgument, wrongReturn, deprecated
		/// Links of a Latte template (`LatteNavigation.brokenLinks`).
		case unknownPresenter, unknownAction, unknownSignal
		/// Its forms and components (`LatteForms.problems`).
		case unknownComponent, unknownField
		/// What it includes (`LatteBlocks.problems`) and its filters (`LatteFilters.problems`).
		case unknownTemplate, unknownBlock, unknownFilter
		/// What a constructor asks for (`NetteServices.problems`).
		case missingService, ambiguousService
	}

	public let kind: Kind
	/// Fully qualified, without a leading `\`.
	public let name: String
	/// Bytes of the name as written.
	public let range: Range<Int>
	/// The arguments of a call, and how many it needs or takes at most. Of a wrong one its position.
	public var count = 0, limit = 0
	/// The names of more services, or the type of a wrong value.
	public var detail = ""
	/// The type a wrong value should have.
	public var expected = ""

	/// Unknown names need a complete index (the project, its packages and PHP's built-ins),
	/// so they are reported only with `unknownNames`. `tree` must be free of syntax errors.
	public static func problems(in tree: PHPSyntaxTree, path: String, index: PHPIndex,
	                            unknownNames: Bool) -> [PHPInspection] {
		// Describes other code to editors and never runs.
		guard !path.hasSuffix(".meta.php") else { return [] }
		var inspector = PHPInspector(tree: tree, path: path, index: index)
		inspector.walk()
		let unknown = unknownNames ? inspector.unknown() : []
		let members = PHPMemberInspector.problems(in: tree, path: path, index: index, unknownNames: unknownNames)
		return (inspector.unusedImports() + unknown + members).sorted { $0.range.lowerBound < $1.range.lowerBound }
	}

	/// Written like calls, but part of the language.
	static let constructs: Set<String> = ["__halt_compiler", "die", "empty", "eval", "exit", "isset", "list", "unset"]
}

nonisolated private struct PHPInspector {
	private static let builtinTypes: Set<String> = [
		"array", "bool", "callable", "false", "float", "int", "iterable", "mixed", "never", "null", "object",
		"parent", "self", "static", "string", "true", "void",
	]
	/// Code asking for a name may run without it.
	private static let guards: Set<String> = [
		"class_exists", "enum_exists", "function_exists", "interface_exists", "is_callable", "trait_exists",
	]

	private struct Import {
		let space: PHPIndex.Space
		let alias: String
		let target: String
		let range: Range<Int>
		let block: Int
	}

	private struct Reference {
		let space: PHPIndex.Space
		/// The names it may mean.
		let names: [String]
		let range: Range<Int>
	}

	/// An alias as used in one namespace block. Lowercase except for constants.
	private struct Use: Hashable {
		let block: Int
		let space: PHPIndex.Space
		let alias: String
	}

	let tree: PHPSyntaxTree
	let path: String
	let index: PHPIndex
	private var scope = PHPNameScope()
	/// The first token of every namespace, in order. Imports are local to one.
	private var blocks: [Int32] = []
	private var imports: [Import] = []
	private var references: [Reference] = []
	private var guarded: Set<String> = []
	/// Tokens of `use` declarations and namespace names.
	private var skipped: [Range<Int>] = []

	init(tree: PHPSyntaxTree, path: String, index: PHPIndex) {
		self.tree = tree
		self.path = path
		self.index = index
	}

	/// Visits nodes in document order without recursion.
	mutating func walk() {
		var stack = [0]
		while let node = stack.popLast() {
			let children = tree.children(of: node)
			switch tree.nodes[node].kind {
			case .namespace:
				scope.apply(node, of: tree)
				blocks.append(tree.nodes[node].firstToken)
				if let name = tree.child(node, .name) { skip(name) }
			case .useDeclaration:
				scope.apply(node, of: tree)
				addImports(node)
				skip(node)
			case .namedType: addClass(node)
			case .newExpression, .staticCall, .classConstFetch, .staticPropertyFetch:
				if let first = children.first { addClass(first) }
			case .extendsClause, .implementsClause, .traitUse: children.forEach { addClass($0) }
			case .binary:
				if children.count == 2, word(before: Int(tree.nodes[children[1]].firstToken)) == "instanceof" {
					addClass(children[1])
				}
			case .call: addCall(node)
			default: break
			}
			stack.append(contentsOf: children.reversed())
		}
	}

	// MARK: Unknown names

	func unknown() -> [PHPInspection] {
		let own = PHPSymbolCollector.symbols(in: tree)
		var known: [String: Bool] = [:]
		return references.compactMap { reference in
			let declared = reference.names.contains { name in
				// Class and function names ignore case.
				let key = "\(reference.space) \(name.lowercased())"
				if let answer = known[key] { return answer }
				// This file counts as it is now, not as indexed.
				let answer = own.contains { PHPIndex.declares($0, name, in: reference.space) }
					|| index.declarations(of: name, in: reference.space).contains { $0.path != path }
				known[key] = answer
				return answer
			}
			guard !declared, let name = reference.names.first,
			      !reference.names.contains(where: { guarded.contains($0.lowercased()) }) else { return nil }
			return PHPInspection(kind: reference.space == .function ? .unknownFunction : .unknownClass,
			                     name: name, range: reference.range)
		}
	}

	private mutating func addClass(_ node: Int) {
		guard tree.nodes[node].kind == .name || tree.nodes[node].kind == .namedType else { return }
		let text = tree.text(of: node)
		guard !Self.builtinTypes.contains(text.lowercased()) else { return }
		references.append(Reference(space: .type, names: [scope.resolveClass(text)], range: bytes(node)))
	}

	private mutating func addCall(_ node: Int) {
		guard let callee = tree.children(of: node).first, tree.nodes[callee].kind == .name else { return }
		let text = tree.text(of: callee)
		let short = PHPNameScope.plain(text).lowercased()
		guard !PHPInspection.constructs.contains(short) else { return }
		if Self.guards.contains(short), let list = tree.child(node, .argumentList),
		   let value = tree.children(of: list).first {
			addGuard(value)
		}
		references.append(Reference(space: .function, names: scope.candidates(text, in: .function), range: bytes(callee)))
	}

	/// `'Vendor\\Name'` or `Name::class`.
	private mutating func addGuard(_ value: Int) {
		let children = tree.children(of: value)
		if tree.nodes[value].kind == .classConstFetch, let first = children.first {
			guarded.insert(scope.resolveClass(tree.text(of: first)).lowercased())
		} else if tree.nodes[value].kind == .literal {
			let text = tree.text(of: value).trimmingPrefix { $0 == "'" || $0 == "\"" }.prefix { $0 != "'" && $0 != "\"" }
			let name = text.split(separator: "\\").joined(separator: "\\")
			if !name.isEmpty { guarded.insert(name.lowercased()) }
		}
	}

	// MARK: Unused imports

	/// An import is used when its alias is written anywhere in its namespace block, also in a
	/// doc comment (types and annotations).
	func unusedImports() -> [PHPInspection] {
		guard !imports.isEmpty else { return [] }
		var used: Set<Use> = []
		var block = 0
		var skip = 0
		var previous = ""
		for (i, token) in tree.tokens.enumerated() {
			while block < blocks.count, blocks[block] <= Int32(i) { block += 1 }
			if token.kind == .docComment {
				let words = tree.text(of: token).split { !($0.isLetter || $0.isNumber || $0 == "_" || $0 == "\\") }
				for word in words where !word.hasPrefix("\\") {
					guard let first = word.split(separator: "\\").first else { continue }
					used.insert(Use(block: block, space: .type, alias: first.lowercased()))
				}
			}
			guard !token.isTrivia else { continue }
			let text = tree.text(of: token)
			defer { previous = text.lowercased() }
			while skip < skipped.count, skipped[skip].upperBound <= i { skip += 1 }
			if skip < skipped.count, skipped[skip].contains(i) { continue }
			// Member and declared names do not refer to imports.
			guard token.kind == .ident || token.kind == .name, !text.hasPrefix("\\"),
			      !["->", "?->", "::", "function", "const"].contains(previous),
			      let first = text.split(separator: "\\").first else { continue }
			used.insert(Use(block: block, space: .type, alias: first.lowercased()))
			if !text.contains("\\") {
				used.insert(Use(block: block, space: .function, alias: text.lowercased()))
				used.insert(Use(block: block, space: .constant, alias: text))
			}
		}
		return imports.filter { !used.contains(Use(block: $0.block, space: $0.space, alias: $0.alias)) }
			.map { PHPInspection(kind: .unusedImport, name: $0.target, range: $0.range) }
	}

	private mutating func addImports(_ node: Int) {
		let space = PHPNameScope.importSpace(node, of: tree, skipping: 1) ?? .type
		for clause in tree.children(of: node, .useClause) {
			let grouped = tree.children(of: clause, .useClause)
			if grouped.isEmpty {
				addImport(clause, prefix: "", space)
			} else if let prefix = tree.child(clause, .name) {
				for inner in grouped {
					addImport(inner, prefix: PHPNameScope.plain(tree.text(of: prefix)) + "\\",
					          PHPNameScope.importSpace(inner, of: tree, skipping: 0) ?? space)
				}
			}
		}
	}

	private mutating func addImport(_ clause: Int, prefix: String, _ space: PHPIndex.Space) {
		let names = tree.children(of: clause, .name).map { tree.text(of: $0) }
		guard let first = names.first else { return }
		let target = prefix + PHPNameScope.plain(first)
		let alias = names.count > 1 ? names[1] : PHPDefinition.short(target)
		imports.append(Import(space: space, alias: space == .constant ? alias : alias.lowercased(), target: target,
		                      range: bytes(clause), block: blocks.count))
	}

	// MARK: Tokens

	private mutating func skip(_ node: Int) {
		skipped.append(Int(tree.nodes[node].firstToken)..<Int(tree.nodes[node].endToken))
	}

	private func bytes(_ node: Int) -> Range<Int> {
		let first = Int(tree.nodes[node].firstToken), last = Int(tree.nodes[node].endToken) - 1
		guard first <= last, tree.tokens.indices.contains(first), tree.tokens.indices.contains(last) else { return 0..<0 }
		return Int(tree.tokens[first].start)..<Int(tree.tokens[last].end)
	}

	private func word(before token: Int) -> String {
		var i = token - 1
		while i >= 0, tree.tokens[i].isTrivia { i -= 1 }
		return i >= 0 ? tree.text(of: tree.tokens[i]).lowercased() : ""
	}
}
