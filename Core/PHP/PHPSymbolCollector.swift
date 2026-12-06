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
					var function = symbol(.function, scope.qualified(tree.text(of: name)), name: name, node: index)
					function.type = returnType(of: index, owner: nil)
					function.referenceParameters = referenceParameters(of: index)
					symbols.append(function)
				}
			case .constDeclaration:
				for element in tree.children(of: index, .constElement) {
					guard let name = child(element, .name) else { continue }
					symbols.append(symbol(.constant, scope.qualified(tree.text(of: name)), name: name, node: element))
				}
			case .call:
				if let constant = definedConstant(index) { symbols.append(constant) }
			default: break
			}
			stack.append(contentsOf: tree.children(of: index).reversed())
		}
	}

	/// The constant made by `define('NAME', value)` with a plain string for its name.
	private func definedConstant(_ call: Int) -> PHPSymbol? {
		let children = tree.children(of: call)
		guard let callee = children.first, tree.nodes[callee].kind == .name,
		      tree.text(of: callee).drop(while: { $0 == "\\" }).lowercased() == "define",
		      let list = tree.child(call, .argumentList), let first = tree.children(of: list).first,
		      tree.nodes[first].kind == .literal else { return nil }
		let text = tree.text(of: first)
		guard text.count > 2, let quote = text.first, quote == "'" || quote == "\"", text.last == quote else { return nil }
		// A namespace separator is written twice in a string.
		let name = String(text.dropFirst().dropLast()).replacingOccurrences(of: "\\\\", with: "\\")
			.drop(while: { $0 == "\\" })
		guard !name.isEmpty, !name.contains(where: { $0 == "$" || $0 == "\n" }) else { return nil }
		var constant = symbol(.constant, String(name), name: first, node: call)
		// The name without its quotes.
		constant.nameRange = (constant.nameRange.lowerBound + 1)..<(constant.nameRange.upperBound - 1)
		return constant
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
		defer { addDocumented(from: index, to: &type) }
		for member in child(index, .classBody).map(tree.children(of:)) ?? [] {
			switch tree.nodes[member].kind {
			case .traitUse: type.traits += names(in: member)
			case .method: addMethod(member, to: &type)
			case .property:
				for element in tree.children(of: member, .propertyElement) {
					guard let variable = child(element, .variable) else { continue }
					var declared = property(variable, node: member)
					let documented = tree.documentation(of: member)?.variable(declared.name, unnamed: true)
					declared.type = resolved(tree.writtenType(of: member), documented, owner: type)
					type.members.append(declared)
				}
			case .classConst:
				for element in tree.children(of: member, .constElement) {
					guard let constant = child(element, .name) else { continue }
					type.members.append(symbol(.classConstant, tree.text(of: constant), name: constant, node: member))
				}
			case .enumCase:
				if let constant = child(member, .name) {
					var value = symbol(.enumCase, tree.text(of: constant), name: constant, node: member)
					value.type = PHPType(classes: type.name.isEmpty ? [] : [type.name])
					type.members.append(value)
				}
			default: break
			}
		}
	}

	private func referenceParameters(of function: Int) -> [Int] {
		guard let list = child(function, .parameterList) else { return [] }
		return tree.children(of: list, .parameter).enumerated().compactMap {
			tree.nodes[$1].modifiers.contains(.byReference) ? $0 : nil
		}
	}

	/// A method, plus the properties promoted from constructor parameters.
	private func addMethod(_ index: Int, to type: inout PHPSymbol) {
		guard let name = child(index, .name) else { return }
		var method = symbol(.method, tree.text(of: name), name: name, node: index)
		method.type = returnType(of: index, owner: type)
		method.referenceParameters = referenceParameters(of: index)
		type.members.append(method)
		guard method.name.lowercased() == "__construct", let list = child(index, .parameterList) else { return }
		let promoting: PHPModifiers = [.public, .protected, .private, .readonly, .final, .publicSet, .protectedSet, .privateSet]
		for parameter in tree.children(of: list, .parameter) {
			let hooked = child(parameter, .propertyHook) != nil
			guard hooked || !tree.nodes[parameter].modifiers.isDisjoint(with: promoting),
			      let variable = child(parameter, .variable) else { continue }
			var promoted = property(variable, node: parameter)
			promoted.modifiers.remove(.byReference)
			let documented = tree.documentation(of: parameter)?.variable(promoted.name, unnamed: true)
				?? tree.documentation(of: index)?.parameters[promoted.name]
			promoted.type = resolved(tree.writtenType(of: parameter), documented, owner: type)
			type.members.append(promoted)
		}
	}

	/// `@property` and `@method` of the class's doc comment.
	private func addDocumented(from index: Int, to type: inout PHPSymbol) {
		guard let comment = tree.docComment(before: Int(tree.nodes[index].firstToken)) else { return }
		let token = tree.tokens[comment]
		let documentation = PHPDocComment(tree.text(of: token))
		let members = documentation.properties.map { (PHPSymbol.Kind.property, $0) }
			+ documentation.methods.map { (PHPSymbol.Kind.method, $0) }
		for (kind, member) in members {
			// A declaration in the code says more than its tag.
			if type.members.contains(where: { $0.kind == kind && $0.name == member.name }) { continue }
			let start = token.start + Int32(member.offset)
			var declared = PHPSymbol(kind: kind, name: member.name, modifiers: member.isStatic ? [.public, .static] : .public,
			                         nameRange: start..<start + Int32(member.name.utf8.count), range: token.start..<token.end)
			declared.type = resolved(PHPType(), member.type, owner: type)
			type.members.append(declared)
		}
	}

	private func returnType(of index: Int, owner: PHPSymbol?) -> PHPType {
		let written = child(index, .returnType).map { tree.writtenType(of: $0) } ?? PHPType()
		return resolved(written, tree.documentation(of: index)?.returns, owner: owner)
	}

	private func resolved(_ written: PHPType, _ documented: PHPType?, owner: PHPSymbol?) -> PHPType {
		let native = written.resolved(in: scope, owner: owner)
		guard let documented else { return native }
		return native.refined(by: documented.resolved(in: scope, owner: owner))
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
