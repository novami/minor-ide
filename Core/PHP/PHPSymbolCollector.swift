/// Extracts the declarations of a file, including those nested in conditions and function bodies.
nonisolated public struct PHPSymbolCollector {
	private let tree: PHPSyntaxTree
	/// Current namespace without a leading `\`, empty for the global one.
	private var namespace = ""
	/// Class imports of the current namespace, keyed by the lowercase alias.
	private var imports: [String: String] = [:]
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
			case .namespace:
				namespace = child(index, .name).map { plain(tree.text(of: $0)) } ?? ""
				imports = [:]
			case .useDeclaration: addImports(index)
			case .classDeclaration: addType(index, .classType)
			case .interfaceDeclaration: addType(index, .interfaceType)
			case .traitDeclaration: addType(index, .traitType)
			case .enumDeclaration: addType(index, .enumType)
			case .function:
				if let name = child(index, .name) {
					symbols.append(symbol(.function, qualified(tree.text(of: name)), name: name, node: index))
				}
			case .constDeclaration:
				for element in children(index, .constElement) {
					guard let name = child(element, .name) else { continue }
					symbols.append(symbol(.constant, qualified(tree.text(of: name)), name: name, node: element))
				}
			default: break
			}
			stack.append(contentsOf: tree.children(of: index).reversed())
		}
	}

	// MARK: Names

	private func plain(_ name: String) -> String {
		name.hasPrefix("\\") ? String(name.dropFirst()) : name
	}

	private func qualified(_ name: String) -> String {
		namespace.isEmpty ? name : namespace + "\\" + name
	}

	/// The fully qualified name of a class referenced here.
	private func resolve(_ name: String) -> String {
		if name.hasPrefix("\\") { return plain(name) }
		let parts = name.split(separator: "\\", maxSplits: 1).map(String.init)
		guard let first = parts.first else { return name }
		let rest = parts.count > 1 ? "\\" + parts[1] : ""
		if !rest.isEmpty, first.lowercased() == "namespace" { return qualified(parts[1]) }
		if let target = imports[first.lowercased()] { return target + rest }
		return qualified(name)
	}

	/// `use A\B as C;` and `use A\{B, C}`; function and constant imports do not name classes.
	private mutating func addImports(_ index: Int) {
		if importsOtherThanClasses(index, skipping: 1) { return }
		for clause in children(index, .useClause) {
			let grouped = children(clause, .useClause)
			if grouped.isEmpty {
				addImport(clause, prefix: "")
			} else if let prefix = child(clause, .name) {
				for inner in grouped where !importsOtherThanClasses(inner, skipping: 0) {
					addImport(inner, prefix: plain(tree.text(of: prefix)) + "\\")
				}
			}
		}
	}

	private mutating func addImport(_ clause: Int, prefix: String) {
		let names = children(clause, .name).map { tree.text(of: $0) }
		guard let first = names.first else { return }
		let target = prefix + plain(first)
		guard let alias = names.count > 1 ? names[1] : target.split(separator: "\\").last.map(String.init) else { return }
		imports[alias.lowercased()] = target
	}

	/// True when the significant token `skipping` positions into the node is `function` or `const`.
	private func importsOtherThanClasses(_ index: Int, skipping: Int) -> Bool {
		let node = tree.nodes[index]
		var skip = skipping
		for token in tree.tokens[Int(node.firstToken)..<Int(node.endToken)] {
			if token.kind == .whitespace || token.kind == .comment || token.kind == .docComment { continue }
			if skip > 0 {
				skip -= 1
				continue
			}
			let word = String(decoding: tree.source[Int(token.start)..<Int(token.end)], as: UTF8.self).lowercased()
			return word == "function" || word == "const"
		}
		return false
	}

	// MARK: Types and members

	private mutating func addType(_ index: Int, _ kind: PHPSymbol.Kind) {
		guard let name = child(index, .name) else { return }
		var type = symbol(kind, qualified(tree.text(of: name)), name: name, node: index)
		type.extends = names(in: child(index, .extendsClause))
		type.implements = names(in: child(index, .implementsClause))
		for member in child(index, .classBody).map(tree.children(of:)) ?? [] {
			switch tree.nodes[member].kind {
			case .traitUse: type.traits += names(in: member)
			case .method: addMethod(member, to: &type)
			case .property:
				for element in children(member, .propertyElement) {
					guard let variable = child(element, .variable) else { continue }
					type.members.append(property(variable, node: member))
				}
			case .classConst:
				for element in children(member, .constElement) {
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
		symbols.append(type)
	}

	/// A method, plus the properties promoted from constructor parameters.
	private func addMethod(_ index: Int, to type: inout PHPSymbol) {
		guard let name = child(index, .name) else { return }
		let method = symbol(.method, tree.text(of: name), name: name, node: index)
		type.members.append(method)
		guard method.name.lowercased() == "__construct", let list = child(index, .parameterList) else { return }
		let promoting: PHPModifiers = [.public, .protected, .private, .readonly, .final, .publicSet, .protectedSet, .privateSet]
		for parameter in children(list, .parameter) {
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
		return children(index, .name).map { resolve(tree.text(of: $0)) }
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

	private func children(_ index: Int, _ kind: PHPNodeKind) -> [Int] {
		tree.children(of: index).filter { tree.nodes[$0].kind == kind }
	}

	private func child(_ index: Int, _ kind: PHPNodeKind) -> Int? {
		tree.children(of: index).first { tree.nodes[$0].kind == kind }
	}
}
