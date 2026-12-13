/// What an expression evaluates to, as far as declared types, doc comments and the assignments
/// before it tell. The flow is followed roughly: an assignment that always runs replaces the ones
/// before it, one in a branch, loop or `try` adds to them, and an `instanceof` check narrows the
/// type inside the branch it guards.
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
			// Either branch. Of the binary operators only `??` passes objects on.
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
		// Without repeats: a class declared twice would double the list at every link of a chain.
		let own = PHPType.unique(receiver.types.map(\.symbol.name).filter { !$0.isEmpty })
		result.classes = PHPType.unique(result.classes.flatMap { $0 == "static" ? own : [$0] })
		result.elements = PHPType.unique(result.elements.flatMap { $0 == "static" ? own : [$0] })
		return result
	}

	/// The type of `$name` at the token `use`, in the function around it among the first
	/// `within` nodes of the chain.
	private mutating func variableType(_ name: String, before use: Int, within: Int, depth: Int) -> PHPType {
		guard depth < Self.maxDepth else { return PHPType() }
		prepareFlow()
		let level = chain.prefix(within).lastIndex { Self.functionKinds.contains(tree.nodes[$0].kind) }
		let owner = level.map { chain[$0] } ?? 0
		let usePath = path(ofToken: use)
		if let classes = narrowed(name, path: usePath, owner: owner) { return PHPType(classes: classes) }
		var result = PHPType()
		var defined = false
		for found in reachingDefinitions(of: name, in: owner, before: use, path: usePath) {
			defined = true
			switch found.definition {
			case .written(let type):
				result.add(type.resolved(in: scope, owner: enclosingType()))
			case .value(let node):
				result.add(self.type(of: node, before: found.token, depth: depth + 1))
			case .element(let node):
				result.add(PHPType(classes: self.type(of: node, before: found.token, depth: depth + 1).elements))
			}
		}
		if defined { return result }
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

	/// The definitions of `$name` before `use` in the body of `owner` that may be the one in
	/// effect, the latest first: down to the first that always runs. `path` leads to `use`.
	private func reachingDefinitions(of name: String, in owner: Int, before use: Int,
	                                 path usePath: [Int]) -> [(token: Int, definition: Definition)] {
		let variable = "$" + name
		var all: [(token: Int, definition: Definition, node: Int)] = []
		func offer(_ token: Int, _ definition: Definition, _ node: Int) {
			// `foreach ($a->b as $a)` reads `$a` before it defines it.
			guard token <= use else { return }
			all.append((token, definition, node))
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
					offer(Int(tree.nodes[parameter].firstToken), .written(type), parameter)
				}
				continue
			case .assignment where end <= use && children.count == 2 && tree.text(of: children[0]) == variable
				&& ["=", "??="].contains(operatorText(after: children[0])):
				if let documented = tree.documentation(of: node)?.variable(name, unnamed: true) {
					offer(first, .written(documented), node)
				} else {
					offer(first, .value(children[1]), node)
				}
			case .foreachStatement where children.count > 2:
				// `as $value` or `as $key => $value`.
				let value = operatorText(after: children[1]) == "=>" && children.count > 3 ? children[2] : children[1]
				if tree.text(of: value).drop(while: { $0 == "&" }) == variable {
					offer(Int(tree.nodes[value].firstToken), .element(children[0]), value)
				}
			case .catchClause:
				if tree.child(node, .variable).map({ tree.text(of: $0) }) == variable {
					offer(first, .written(tree.writtenType(of: node)), node)
				}
			default: break
			}
			stack += children
		}
		// `@var Type $name` also stands on its own.
		let start = Int(tree.nodes[owner].firstToken)
		let latest = max(start, all.map(\.token).max() ?? start)
		for token in latest..<max(latest, min(use, tree.tokens.count))
		where tree.tokens[token].kind == .docComment && !skipped.contains(where: { $0.contains(token) }) {
			if let documented = PHPDocComment(tree.text(of: tree.tokens[token])).variable(name, unnamed: false) {
				offer(token, .written(documented), -1)
			}
		}
		var reaching: [(token: Int, definition: Definition)] = []
		for found in all.sorted(by: { $0.token > $1.token }) {
			let relation = flow(of: found.node, to: usePath)
			if relation == .exclusive { continue }
			reaching.append((found.token, found.definition))
			if relation == .always { break }
		}
		return reaching
	}

	// MARK: Flow

	private enum Relation { case always, sometimes, exclusive }

	/// Parent of every node, built on first use.
	private mutating func prepareFlow() {
		guard parents.isEmpty else { return }
		parents = Array(repeating: -1, count: tree.nodes.count)
		for node in tree.nodes.indices {
			var child = Int(tree.nodes[node].firstChild)
			while tree.nodes.indices.contains(child) {
				parents[child] = Int32(node)
				child = Int(tree.nodes[child].nextSibling)
			}
		}
	}

	/// The nodes from the root down to the deepest one covering `token`.
	private func path(ofToken token: Int) -> [Int] {
		var path = [0]
		while let next = tree.children(of: path[path.count - 1]).first(where: {
			Int(tree.nodes[$0].firstToken) <= token && token < Int(tree.nodes[$0].endToken)
		}) {
			path.append(next)
		}
		return path
	}

	private func path(ofNode node: Int) -> [Int] {
		var path: [Int] = []
		var current = node
		while current >= 0 {
			path.append(current)
			current = Int(parents[current])
		}
		return path.reversed()
	}

	/// Whether an assignment in `node` happens whenever the code at `usePath` runs.
	private func flow(of node: Int, to usePath: [Int]) -> Relation {
		guard node >= 0 else { return .always }
		let definition = path(ofNode: node)
		var shared = 0
		while shared < definition.count, shared < usePath.count, definition[shared] == usePath[shared] { shared += 1 }
		// Both ends within one node: the code in between is not a branch to the other.
		if shared == definition.count || shared == usePath.count { return .always }
		let parent = definition[shared - 1]
		let (a, b) = (definition[shared], usePath[shared])
		let kind = tree.nodes[parent].kind
		if kind == .ifStatement || kind == .ternary {
			let siblings = tree.children(of: parent)
			func group(_ child: Int) -> Int {
				guard let position = siblings.firstIndex(of: child), position > 0 else { return -1 }
				let clause = tree.nodes[child].kind
				return clause == .elseIfClause || clause == .elseClause || kind == .ternary ? position : 0
			}
			if group(a) >= 0, group(b) >= 0, group(a) != group(b) { return .exclusive }
		}
		for index in shared..<definition.count where isConditional(parent: definition[index - 1], child: definition[index]) {
			return .sometimes
		}
		return .always
	}

	/// Whether `child` of `parent` may be skipped.
	private func isConditional(parent: Int, child: Int) -> Bool {
		let siblings = tree.children(of: parent)
		let isFirst = siblings.first == child
		switch tree.nodes[parent].kind {
		case .ifStatement, .whileStatement, .forStatement, .ternary: return !isFirst
		case .elseIfClause: return !isFirst
		case .elseClause, .foreachStatement, .switchStatement, .caseClause, .defaultClause, .tryStatement,
		     .catchClause, .finallyClause, .matchArm:
			return !(tree.nodes[parent].kind == .foreachStatement && isFirst)
		case .binary:
			return !isFirst && ["&&", "||", "and", "or", "??"].contains(operatorText(after: siblings[0]).lowercased())
		default: return false
		}
	}

	// MARK: Narrowing

	/// The classes `$name` is known to be at `path`, from `instanceof` checks around it. Nil when there are none.
	private mutating func narrowed(_ name: String, path: [Int], owner: Int) -> [String]? {
		guard let start = path.firstIndex(of: owner) else { return nil }
		var i = path.count - 1
		while i > start {
			let child = path[i], parent = path[i - 1]
			i -= 1
			let siblings = tree.children(of: parent)
			guard let position = siblings.firstIndex(of: child) else { continue }
			var found: [String]?
			switch tree.nodes[parent].kind {
			case .ifStatement where position > 0:
				let clause = tree.nodes[child].kind
				found = narrows(siblings[0], name, positive: clause != .elseIfClause && clause != .elseClause)
			case .elseIfClause where position > 0, .whileStatement where position > 0:
				found = narrows(siblings[0], name, positive: true)
			case .ternary where siblings.count > 2 && position > 0:
				found = narrows(siblings[0], name, positive: position == 1)
			case .binary where position > 0:
				let op = operatorText(after: siblings[0]).lowercased()
				guard ["&&", "and", "||", "or"].contains(op) else { break }
				for earlier in siblings[..<position] {
					found = narrows(earlier, name, positive: op == "&&" || op == "and")
					if found != nil { break }
				}
			case .block, .file:
				// A check that leaves the block when it fails holds for what follows.
				for earlier in siblings[..<position].reversed() {
					if let condition = leavingCondition(earlier) ?? assertion(earlier) {
						found = narrows(condition.node, name, positive: condition.positive)
						if found != nil { break }
					}
				}
			default: break
			}
			if let found { return found }
		}
		return nil
	}

	/// The classes `$name` is when the condition `node` is true or false. Nil when it does not say.
	private mutating func narrows(_ node: Int, _ name: String, positive: Bool) -> [String]? {
		let children = tree.children(of: node)
		switch tree.nodes[node].kind {
		case .parenthesized:
			return children.first.flatMap { narrows($0, name, positive: positive) }
		case .unary where tree.text(of: node).hasPrefix("!"):
			return children.first.flatMap { narrows($0, name, positive: !positive) }
		case .binary where children.count > 1:
			switch operatorText(after: children[0]).lowercased() {
			case "instanceof":
				guard positive, tree.text(of: children[0]) == "$" + name, tree.nodes[children[1]].kind == .name else { return nil }
				return classNames(tree.text(of: children[1]))
			case "&&", "and":
				guard positive else { return nil }
				for child in children { if let result = narrows(child, name, positive: true) { return result } }
				return nil
			case "||", "or":
				if !positive {
					for child in children { if let result = narrows(child, name, positive: false) { return result } }
					return nil
				}
				// `$x instanceof A || $x instanceof B`: one of them.
				var all: [String] = []
				for child in children {
					guard let result = narrows(child, name, positive: true) else { return nil }
					all += result
				}
				return all
			default: return nil
			}
		default: return nil
		}
	}

	/// The condition of `if (...) return;`, a statement that has no other branch and ends the block.
	private func leavingCondition(_ node: Int) -> (node: Int, positive: Bool)? {
		guard tree.nodes[node].kind == .ifStatement else { return nil }
		let children = tree.children(of: node)
		guard children.count == 2, let body = children.last else { return nil }
		let statements = tree.nodes[body].kind == .block ? tree.children(of: body) : [body]
		guard let last = statements.last else { return nil }
		let ends: Set<PHPNodeKind> = [.returnStatement, .breakStatement, .continueStatement]
		let throwing = tree.nodes[last].kind == .expressionStatement
			&& tree.children(of: last).first.map { tree.nodes[$0].kind == .throwExpression } == true
		return ends.contains(tree.nodes[last].kind) || throwing ? (children[0], false) : nil
	}

	/// `assert($x instanceof A);`
	private func assertion(_ node: Int) -> (node: Int, positive: Bool)? {
		guard tree.nodes[node].kind == .expressionStatement, let call = tree.children(of: node).first,
		      tree.nodes[call].kind == .call, let callee = tree.children(of: call).first,
		      tree.text(of: callee).lowercased() == "assert", let list = tree.child(call, .argumentList),
		      let condition = tree.children(of: list).first else { return nil }
		return (condition, true)
	}

	/// The first token after a node, trivia aside.
	private func operatorText(after node: Int) -> String {
		var i = Int(tree.nodes[node].endToken)
		while i < tree.tokens.count, tree.tokens[i].isTrivia { i += 1 }
		return i < tree.tokens.count ? tree.text(of: tree.tokens[i]) : ""
	}
}
