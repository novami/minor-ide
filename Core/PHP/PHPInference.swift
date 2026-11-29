/// What an expression evaluates to, as far as declared types, doc comments and the assignments
/// before it tell. The flow of the code is not followed: the last definition written wins.
nonisolated extension PHPDefinition {
	/// Longest chain of variables and calls followed.
	private static let maxDepth = 64
	private static let functionKinds: Set<PHPNodeKind> = [.function, .method, .closure, .arrowFunction]

	/// The type of the expression `node`, for a read at the token `use`.
	mutating func type(of node: Int, before use: Int, depth: Int = 0) -> PHPType {
		guard depth < Self.maxDepth, budget > 0 else { return PHPType() }
		budget -= 1
		let children = tree.children(of: node)
		switch tree.nodes[node].kind {
		case .variable:
			let text = tree.text(of: node)
			if text == "$this" { return PHPType(classes: enclosingType().map { $0.name.isEmpty ? [] : [$0.name] } ?? []) }
			return variableType(String(text.dropFirst()), before: use, within: chain.count, depth: depth + 1)
		case .newExpression:
			return PHPType(classes: tree.child(node, .name).map { classNames(tree.text(of: $0)) } ?? [])
		case .parenthesized, .cloneExpression:
			return children.first.map { type(of: $0, before: use, depth: depth + 1) } ?? PHPType()
		case .assignment:
			return children.last.map { type(of: $0, before: use, depth: depth + 1) } ?? PHPType()
		case .ternary, .binary:
			// Either branch; of the binary operators only `??` passes objects on.
			let isCoalesce = children.count > 1 && operatorText(after: children[0]) == "??"
			guard tree.nodes[node].kind == .ternary || isCoalesce else { return PHPType() }
			var result = PHPType()
			for child in tree.nodes[node].kind == .ternary && children.count > 2 ? Array(children.dropFirst()) : children {
				result.add(type(of: child, before: use, depth: depth + 1))
			}
			return result
		case .arrayAccess:
			return PHPType(classes: children.first.map { type(of: $0, before: use, depth: depth + 1).elements } ?? [])
		case .call:
			guard let name = children.first, tree.nodes[name].kind == .name else { return PHPType() }
			return functions(tree.text(of: name)).first?.symbol.type ?? PHPType()
		case .methodCall, .propertyFetch, .staticCall, .staticPropertyFetch, .classConstFetch:
			return memberType(of: node, before: use, depth: depth + 1)
		default:
			return PHPType()
		}
	}

	private mutating func memberType(of node: Int, before use: Int, depth: Int) -> PHPType {
		let children = tree.children(of: node)
		guard children.count > 1 else { return PHPType() }
		let access = tree.nodes[node].kind
		let expected: PHPNodeKind = access == .staticPropertyFetch ? .variable : .name
		guard tree.nodes[children[1]].kind == expected, let receiver = receiver(of: node, before: use, depth: depth) else {
			return PHPType()
		}
		var name = tree.text(of: children[1])
		if access == .staticPropertyFetch { name = String(name.dropFirst()) }
		let kinds: Set<PHPSymbol.Kind> = switch access {
		case .methodCall, .staticCall: [.method]
		case .classConstFetch: [.enumCase]
		default: [.property]
		}
		var result = search(name, kinds, in: receiver.types).first?.symbol.type ?? PHPType()
		// `static` is the class the member was reached through.
		let own = receiver.types.map(\.symbol.name).filter { !$0.isEmpty }
		result.classes = result.classes.flatMap { $0 == "static" ? own : [$0] }
		result.elements = result.elements.flatMap { $0 == "static" ? own : [$0] }
		return result
	}

	/// The type of `$name` at the token `use`, in the function around it among the first
	/// `within` nodes of the chain.
	private mutating func variableType(_ name: String, before use: Int, within: Int, depth: Int) -> PHPType {
		guard depth < Self.maxDepth else { return PHPType() }
		let level = chain.prefix(within).lastIndex { Self.functionKinds.contains(tree.nodes[$0].kind) }
		let owner = level.map { chain[$0] } ?? 0
		if let found = lastDefinition(of: name, in: owner, before: use) {
			switch found.definition {
			case .written(let type):
				return type.resolved(in: scope, owner: enclosingType())
			case .value(let node):
				return self.type(of: node, before: found.token, depth: depth + 1)
			case .element(let node):
				return PHPType(classes: self.type(of: node, before: found.token, depth: depth + 1).elements)
			}
		}
		// Closures take outer variables by `use`, arrow functions see them all.
		guard let level else { return PHPType() }
		let sees = tree.nodes[owner].kind == .arrowFunction || tree.child(owner, .closureUse).map { clause in
			tree.children(of: clause).contains { tree.text(of: $0).hasSuffix("$" + name) }
		} == true
		guard sees else { return PHPType() }
		return variableType(name, before: Int(tree.nodes[owner].firstToken), within: level, depth: depth + 1)
	}

	private enum Definition {
		/// A type written in the code or a doc comment.
		case written(PHPType)
		/// Assigned from an expression.
		case value(Int)
		/// A value of the iterated expression.
		case element(Int)
	}

	/// The definition of `$name` written last before `use` in the body of `owner`.
	private func lastDefinition(of name: String, in owner: Int, before use: Int) -> (token: Int, definition: Definition)? {
		let variable = "$" + name
		var best: (token: Int, definition: Definition)?
		func offer(_ token: Int, _ definition: Definition) {
			if token >= (best?.token ?? -1) { best = (token, definition) }
		}
		var stack = tree.children(of: owner)
		var skipped: [Range<Int>] = []
		while let node = stack.popLast() {
			let first = Int(tree.nodes[node].firstToken), end = Int(tree.nodes[node].endToken)
			guard first < use else { continue }
			let kind = tree.nodes[node].kind
			if Self.functionKinds.contains(kind) || kind == .classBody {
				skipped.append(first..<end)
				continue
			}
			let children = tree.children(of: node)
			switch kind {
			case .parameterList:
				let documented = tree.documentation(of: owner)?.parameters[name]
				for parameter in children where tree.child(parameter, .variable).map({ tree.text(of: $0) }) == variable {
					var type = tree.writtenType(of: parameter)
					if let documented { type = type.refined(by: documented) }
					offer(Int(tree.nodes[parameter].firstToken), .written(type))
				}
				continue
			case .assignment where end <= use && children.count == 2 && tree.text(of: children[0]) == variable
				&& ["=", "??="].contains(operatorText(after: children[0])):
				if let documented = tree.documentation(of: node)?.variable(name, unnamed: true) {
					offer(first, .written(documented))
				} else {
					offer(first, .value(children[1]))
				}
			case .foreachStatement where children.count > 2:
				// `as $value` or `as $key => $value`.
				let value = operatorText(after: children[1]) == "=>" && children.count > 3 ? children[2] : children[1]
				if tree.text(of: value).drop(while: { $0 == "&" }) == variable {
					offer(Int(tree.nodes[value].firstToken), .element(children[0]))
				}
			case .catchClause:
				if tree.child(node, .variable).map({ tree.text(of: $0) }) == variable {
					offer(first, .written(tree.writtenType(of: node)))
				}
			default: break
			}
			stack += children
		}
		// `@var Type $name` also stands on its own.
		let start = Int(tree.nodes[owner].firstToken)
		for token in max(start, best?.token ?? start)..<max(start, min(use, tree.tokens.count))
		where tree.tokens[token].kind == .docComment && !skipped.contains(where: { $0.contains(token) }) {
			if let documented = PHPDocComment(tree.text(of: tree.tokens[token])).variable(name, unnamed: false) {
				offer(token, .written(documented))
			}
		}
		return best
	}

	/// The first token after a node, trivia aside.
	private func operatorText(after node: Int) -> String {
		var i = Int(tree.nodes[node].endToken)
		while i < tree.tokens.count, tree.tokens[i].isTrivia { i += 1 }
		return i < tree.tokens.count ? tree.text(of: tree.tokens[i]) : ""
	}
}
