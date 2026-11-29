/// Extracts the declarations of a file, including those nested in conditions and function bodies.
nonisolated public struct PHPSymbolCollector {
	private let tree: PHPSyntaxTree
	private var scope = PHPNameScope()
	private var symbols: [PHPSymbol] = []

	public static func symbols(in tree: PHPSyntaxTree) -> [PHPSymbol] {
		var collector = PHPSymbolCollector(tree: tree)
		collector.walk()
		return collector.symbols
	}

	private init(tree: PHPSyntaxTree) {
		self.tree = tree
	}

	/// Visits nodes in document order without recursion.
	private mutating func walk() {
		var stack = [0]
		while let index = stack.popLast() {
			guard tree.nodes.indices.contains(index) else { continue }
			switch tree.nodes[index].kind {
			case .namespace, .useDeclaration: scope.apply(index, of: tree)
			case .classDeclaration: addType(index, .classType)
			case .interfaceDeclaration: addType(index, .interfaceType)
			case .traitDeclaration: addType(index, .traitType)
			case .enumDeclaration: addType(index, .enumType)
			case .function:
				if let name = child(index, .name) {
					symbols.append(symbol(.function, scope.qualified(tree.text(of: name)), name: name, node: index))
				}
			case .constDeclaration:
				for element in tree.children(of: index, .constElement) {
					guard let name = child(element, .name) else { continue }
					symbols.append(symbol(.constant, scope.qualified(tree.text(of: name)), name: name, node: element))
				}
			default: break
			}
			stack.append(contentsOf: tree.children(of: index).reversed())
		}
	}

	// MARK: Types and members

	private mutating func addType(_ index: Int, _ kind: PHPSymbol.Kind) {
		guard let name = child(index, .name) else { return }
		var type = symbol(kind, scope.qualified(tree.text(of: name)), name: name, node: index)
		fill(&type, from: index)
		symbols.append(type)
	}

	/// An anonymous class as a nameless type, for looking up its members.
	static func anonymousClass(at index: Int, of tree: PHPSyntaxTree, scope: PHPNameScope) -> PHPSymbol {
		var collector = PHPSymbolCollector(tree: tree)
		collector.scope = scope
		var type = PHPSymbol(kind: .classType, name: "", nameRange: 0..<0, range: 0..<0)
		collector.fill(&type, from: index)
		return type
	}

	/// Supertypes, traits and members of a class-like node.
	private func fill(_ type: inout PHPSymbol, from index: Int) {
		type.extends = names(in: child(index, .extendsClause))
		type.implements = names(in: child(index, .implementsClause))
		for member in child(index, .classBody).map(tree.children(of:)) ?? [] {
			switch tree.nodes[member].kind {
			case .traitUse: type.traits += names(in: member)
			case .method: addMethod(member, to: &type)
			case .property:
				for element in tree.children(of: member, .propertyElement) {
					guard let variable = child(element, .variable) else { continue }
					type.members.append(property(variable, node: member))
				}
			case .classConst:
				for element in tree.children(of: member, .constElement) {
					guard let constant = child(element, .name) else { continue }
					type.members.append(symbol(.classConstant, tree.text(of: constant), name: constant, node: member))
				}
			case .enumCase:
				if let constant = child(member, .name) {
					type.members.append(symbol(.enumCase, tree.text(of: constant), name: constant, node: member))
				}
			default: break
			}
		}
	}

	/// A method, plus the properties promoted from constructor parameters.
	private func addMethod(_ index: Int, to type: inout PHPSymbol) {
		guard let name = child(index, .name) else { return }
		let method = symbol(.method, tree.text(of: name), name: name, node: index)
		type.members.append(method)
		guard method.name.lowercased() == "__construct", let list = child(index, .parameterList) else { return }
		let promoting: PHPModifiers = [.public, .protected, .private, .readonly, .final, .publicSet, .protectedSet, .privateSet]
		for parameter in tree.children(of: list, .parameter) {
			let hooked = child(parameter, .propertyHook) != nil
			guard hooked || !tree.nodes[parameter].modifiers.isDisjoint(with: promoting),
			      let variable = child(parameter, .variable) else { continue }
			var promoted = property(variable, node: parameter)
			promoted.modifiers.remove(.byReference)
			type.members.append(promoted)
		}
	}

	private func property(_ variable: Int, node: Int) -> PHPSymbol {
		var result = symbol(.property, String(tree.text(of: variable).dropFirst()), name: variable, node: node)
		result.modifiers = tree.nodes[node].modifiers
		return result
	}

	private func names(in index: Int?) -> [String] {
		guard let index else { return [] }
		return tree.children(of: index, .name).map { scope.resolveClass(tree.text(of: $0)) }
	}

	// MARK: Nodes

	private func symbol(_ kind: PHPSymbol.Kind, _ text: String, name: Int, node: Int) -> PHPSymbol {
		PHPSymbol(kind: kind, name: text, modifiers: tree.nodes[node].modifiers,
		          nameRange: bytes(name), range: bytes(node))
	}

	private func bytes(_ index: Int) -> Range<Int32> {
		let node = tree.nodes[index]
		let first = Int(node.firstToken), last = Int(node.endToken) - 1
		guard first <= last, tree.tokens.indices.contains(first), tree.tokens.indices.contains(last) else { return 0..<0 }
		return tree.tokens[first].start..<tree.tokens[last].end
	}

	private func child(_ index: Int, _ kind: PHPNodeKind) -> Int? {
		tree.child(index, kind)
	}
}
