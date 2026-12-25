/// What an expression evaluates to, as far as declared types, doc comments and the assignments
/// before it tell. The flow is followed roughly: an assignment that always runs replaces the ones
/// before it, one in a branch, loop or `try` adds to them, one further down in a loop comes back with
/// its next round, and a check of the class narrows the type inside the branch it guards. Templates are followed in `PHPGenericInference.swift`.
nonisolated extension PHPDefinition {
	/// Longest chain of variables and calls followed.
	static let maxDepth = 64
	/// Elements of one array literal looked at.
	private static let maxElements = 50
	/// Assignments of one property looked at.
	private static let maxAssigned = 10
	/// How much of the budget a value brought back by a loop takes, loops in loops branch quickly.
	static let loopCost = 5
	static let functionKinds: Set<PHPNodeKind> = [.function, .method, .closure, .arrowFunction]

	/// The type of the expression `node`, for a read at the token `use`.
	mutating func type(of node: Int, before use: Int, depth: Int = 0) -> PHPType {
		guard depth < Self.maxDepth, budget > 0 else { return PHPType() }
		let kind = tree.nodes[node].kind
		if kind == .literal || kind == .interpolatedString { return PHPType() }
		budget -= 1
		let children = tree.children(of: node)
		func inner(_ child: Int) -> PHPType { type(of: child, before: use, depth: depth + 1) }
		switch kind {
		case .variable:
			let text = tree.text(of: node)
			if text == "$this" { return PHPType(classes: enclosingType().map { $0.name.isEmpty ? [] : [$0.name] } ?? []) }
			return variableType(String(text.dropFirst()), before: use, depth: depth + 1)
		case .newExpression:
			return created(node, before: use, depth: depth + 1)
		case .parenthesized, .cloneExpression:
			return children.first.map(inner) ?? PHPType()
		case .assignment:
			return children.last.map(inner) ?? PHPType()
		case .ternary, .binary:
			// Either branch. Of the binary operators only `??` passes objects on.
			let isCoalesce = children.count > 1 && operatorText(after: children[0]) == "??"
			guard kind == .ternary || isCoalesce else { return PHPType() }
			var result = PHPType()
			for child in kind == .ternary && children.count > 2 ? Array(children.dropFirst()) : children { result.add(inner(child)) }
			return result
		case .matchExpression:
			var result = PHPType()
			for arm in children where tree.nodes[arm].kind == .matchArm { tree.children(of: arm).last.map { result.add(inner($0)) } }
			return result
		case .arrayLiteral:
			return arrayType(of: children, before: use, depth: depth + 1)
		case .cast:
			guard let value = children.first, tree.nodes[value].kind == .arrayLiteral,
			      tree.text(of: node).dropFirst().drop(while: { $0 == " " }).lowercased().hasPrefix("object") else { return PHPType() }
			let fields = inner(value).parts.flatMap(\.fields)
			return PHPType(parts: [.init(name: "stdClass", fields: fields)])
		case .arrayAccess:
			guard let array = children.first else { return PHPType() }
			if let checked = checkedType(of: node, before: use) { return checked }
			let type = inner(array)
			if children.count > 1, let key = key(children[1]) {
				if let field = type.field(key) { return field }
				// A row holds columns and is not a list of something.
				if !type.rowSources.isEmpty { return rowType(key, of: type) }
			}
			return element(of: type, depth: depth + 1)
		case .closure, .arrowFunction:
			return PHPType(parts: [.init(name: "Closure"), .init(kind: .callable, arguments: [result(of: node, depth: depth + 1)])])
		case .call:
			return callType(of: node, before: use, depth: depth + 1)
		case .classConstFetch where children.count > 1 && tree.text(of: children[1]).lowercased() == "class":
			let named = tree.nodes[children[0]].kind == .name ? PHPType(classes: classNames(tree.text(of: children[0]))) : inner(children[0])
			return named.isEmpty ? named : PHPType(parts: [.init(kind: .classString, arguments: [named])])
		case .propertyFetch, .staticPropertyFetch:
			return checkedType(of: node, before: use) ?? memberType(of: node, before: use, depth: depth + 1)
		case .methodCall, .staticCall, .classConstFetch:
			return memberType(of: node, before: use, depth: depth + 1)
		default:
			return PHPType()
		}
	}

	/// The keys and values of an array literal.
	private mutating func arrayType(of elements: [Int], before use: Int, depth: Int) -> PHPType {
		var values = PHPType(), fields: [PHPType.Field] = []
		for (position, element) in elements.prefix(Self.maxElements).enumerated() {
			guard let value = tree.children(of: element).last else { continue }
			var found = type(of: value, before: use, depth: depth)
			if tree.nodes[element].modifiers.contains(.variadic) {
				fields += found.parts.flatMap(\.fields)
				found = self.element(of: found, depth: depth)
			} else {
				let written = tree.children(of: element).dropLast().first
				if let name = written == nil ? String(position) : key(written ?? 0) { fields.append(.init(name: name, type: found)) }
			}
			values.add(found)
		}
		return PHPType(parts: [.init(kind: .array, arguments: values.isEmpty ? [] : [values], fields: Array(fields.prefix(PHPType.maxFields)))])
	}

	/// A key written as a plain string or number.
	func key(_ node: Int) -> String? {
		guard tree.nodes[node].kind == .literal else { return nil }
		let text = tree.text(of: node)
		if let quote = text.first, quote == "'" || quote == "\"" {
			return text.count > 1 && !text.contains("\\") ? String(text.dropFirst().dropLast()) : nil
		}
		return text.allSatisfy(\.isNumber) ? text : nil
	}

	/// The type of a variable at a token that the scope was moved to.
	mutating func type(ofVariable name: String, before token: Int) -> PHPType { variableType(name, before: token, depth: 0) }

	/// The type of `$name` at the token `use`, in the function around it.
	private mutating func variableType(_ name: String, before use: Int, depth: Int) -> PHPType {
		guard depth < Self.maxDepth else { return PHPType() }
		prepareFlow()
		let level = chain.lastIndex { Self.functionKinds.contains(tree.nodes[$0].kind) }
		let owner = level.map { chain[$0] } ?? 0
		let usePath = path(ofToken: use)
		let reaching = reachingDefinitions(of: name, in: owner, before: use, path: usePath)
		var result = PHPType(), checkEnd = -1
		if asked.contains("$" + name), let checked = narrowed("$" + name, path: usePath, owner: owner),
		   // What the variable gets after the check is not what was checked.
		   !reaching.contains(where: { $0.loop == nil && $0.token > checked.end }) {
			result = PHPType(classes: checked.classes)
			checkEnd = checked.end
		}
		for found in reaching {
			// Only what a loop after the check brings back adds to what was checked.
			if checkEnd >= 0, (found.loop ?? -1) < checkEnd { continue }
			if found.loop != nil {
				guard budget > Self.loopCost, typing.insert(found.token).inserted else { continue }
				budget -= Self.loopCost
			}
			defer { if found.loop != nil { typing.remove(found.token) } }
			switch found.definition {
			case .written(let type):
				result.add(resolved(type))
			case .parameter(let position, let type):
				result.add(parameterType(resolved(type), position, of: owner, depth: depth + 1))
			case .value(let node):
				result.add(self.type(of: node, before: found.token, depth: depth + 1))
			case .element(let node):
				result.add(element(of: self.type(of: node, before: found.token, depth: depth + 1), depth: depth + 1))
			case .part(let node, let keys, let ofElement):
				var type = self.type(of: node, before: found.token, depth: depth + 1)
				if ofElement { type = element(of: type, depth: depth + 1) }
				for key in keys { type = key.flatMap { type.field($0) } ?? element(of: type, depth: depth + 1) }
				result.add(type)
			case .added(let node, let key):
				let type = self.type(of: node, before: found.token, depth: depth + 1)
				let fields = key.map { [PHPType.Field(name: $0, type: type)] } ?? []
				result.add(PHPType(parts: [.init(kind: .array, arguments: type.isEmpty ? [] : [type], fields: fields)]))
			}
		}
		if !reaching.isEmpty { return result }
		guard let level, sees(name, from: owner) else { return level == nil ? given[name] ?? PHPType() : PHPType() }
		// Its value may come from other variables that the closure does not see.
		let saved = chain
		chain = Array(chain.prefix(level))
		defer { chain = saved }
		return variableType(name, before: Int(tree.nodes[owner].firstToken), depth: depth + 1)
	}

	/// What a call through a value runs.
	enum Callable {
		/// A closure or arrow function in this file, with the token where the statement that keeps it starts.
		case closure(Int, start: Int)
		case declared(PHPIndex.Declaration)
		/// Whatever is given, as `@param callable(int $id): string $run` describes it.
		case documented(PHPCallback)
		/// What a property holds, its doc comment may describe it.
		case property(PHPIndex.Declaration)
	}

	/// The functions the expression `node` may hold, for a call at the token `use`: closures, `name(...)`, names in strings,
	/// objects with `__invoke()` and what doc comments describe.
	mutating func callables(in node: Int, before use: Int, start: Int? = nil, depth: Int = 0) -> [Callable] {
		guard depth < Self.maxDepth, budget > 0 else { return [] }
		budget -= 1
		let children = tree.children(of: node)
		switch tree.nodes[node].kind {
		case .closure, .arrowFunction: return [.closure(node, start: start ?? Int(tree.nodes[node].firstToken))]
		case .parenthesized: return children.first.map { callables(in: $0, before: use, start: start, depth: depth + 1) } ?? []
		case .assignment: return children.last.map { callables(in: $0, before: use, start: start, depth: depth + 1) } ?? []
		case .ternary, .binary:
			return children.suffix(2).flatMap { callables(in: $0, before: use, start: start, depth: depth + 1) }
		case .literal:
			return key(node).map { functions("\\" + $0.drop { $0 == "\\" }).map(Callable.declared) } ?? []
		case .call, .methodCall, .staticCall:
			guard isFirstClass(node) else { break }
			let named = tree.nodes[node].kind == .call ? children.first : children.dropFirst().first
			guard let named, tree.nodes[named].kind == .name else { break }
			let saved = chain
			defer { chain = saved }
			return resolve(token: Int(tree.nodes[named].firstToken)).map(Callable.declared)
		case .variable:
			let kept = kept(in: String(tree.text(of: node).dropFirst()), before: use, depth: depth + 1)
			if !kept.isEmpty { return kept }
		case .propertyFetch, .staticPropertyFetch:
			let assigned = assigned(to: node, depth: depth + 1), saved = chain
			let properties = children.count > 1 ? resolve(token: Int(tree.nodes[children[1]].firstToken)).filter { $0.symbol.kind == .property } : []
			chain = saved
			let types = type(of: node, before: use, depth: depth + 1).classes.filter { $0.lowercased() != "closure" }
			return assigned + properties.map(Callable.property) + search("__invoke", [.method], in: lookup(types)).map(Callable.declared)
		default: break
		}
		let types = type(of: node, before: use, depth: depth + 1).classes.filter { $0.lowercased() != "closure" }
		return search("__invoke", [.method], in: lookup(types)).map(Callable.declared)
	}

	/// The functions assigned to a property of `$this` in the class around.
	private mutating func assigned(to property: Int, depth: Int) -> [Callable] {
		let parts = tree.children(of: property)
		guard parts.count > 1, ["$this", "self", "static"].contains(tree.text(of: parts[0])), let body = chain.last(where: { tree.nodes[$0].kind == .classBody }) else { return [] }
		let name = tree.text(of: parts[1]), kind = tree.nodes[property].kind
		var values: [(token: Int, value: Int)] = [], stack = [body]
		while let node = stack.popLast(), values.count < Self.maxAssigned {
			let children = tree.children(of: node)
			// Inside of it `$this` is another object.
			if tree.nodes[node].kind == .classBody, node != body { continue }
			stack += children.reversed()
			guard tree.nodes[node].kind == .assignment, children.count == 2, tree.nodes[children[0]].kind == kind else { continue }
			let target = tree.children(of: children[0])
			guard target.count > 1, tree.text(of: target[1]) == name, ["$this", "self", "static"].contains(tree.text(of: target[0])) else { continue }
			values.append((Int(tree.nodes[node].firstToken), children[1]))
		}
		let saved = chain
		defer { chain = saved }
		return values.flatMap { token, value in
			locate(token)
			return callables(in: value, before: token, start: token, depth: depth + 1)
		}
	}

	/// `f(...)`.
	private func isFirstClass(_ call: Int) -> Bool {
		guard let list = tree.child(call, .argumentList), let only = tree.children(of: list).first else { return false }
		return tree.nodes[only].modifiers.contains(.variadic) && tree.children(of: only).isEmpty
	}

	/// The functions assigned to a variable, in the function around it or in one whose variables it sees.
	private mutating func kept(in name: String, before use: Int, depth: Int) -> [Callable] {
		prepareFlow()
		let level = chain.lastIndex { Self.functionKinds.contains(tree.nodes[$0].kind) }
		let owner = level.map { chain[$0] } ?? 0
		let reaching = reachingDefinitions(of: name, in: owner, before: use, path: path(ofToken: use))
		if !reaching.isEmpty {
			return reaching.flatMap { found -> [Callable] in
				switch found.definition {
				case .value(let value) where found.loop == nil:
					return callables(in: value, before: found.token, start: found.token, depth: depth + 1)
				case .parameter:
					let comment = tree.docComment(before: Int(tree.nodes[owner].firstToken)).map { tree.text(of: tree.tokens[$0]) }
					return comment.flatMap { PHPCallback(parameter: name, in: $0) }.map { [.documented($0)] } ?? []
				default: return []
				}
			}
		}
		guard let level, sees(name, from: owner) else { return [] }
		let saved = chain
		chain = Array(chain.prefix(level))
		defer { chain = saved }
		return kept(in: name, before: Int(tree.nodes[owner].firstToken), depth: depth + 1)
	}

	/// Closures take outer variables by `use`, arrow functions see them all.
	private func sees(_ name: String, from owner: Int) -> Bool {
		tree.nodes[owner].kind == .arrowFunction || tree.child(owner, .closureUse).map { clause in
			tree.children(of: clause).contains { tree.text(of: $0).hasSuffix("$" + name) }
		} == true
	}

	private enum Definition {
		/// A type written in the code or a doc comment.
		case written(PHPType)
		/// The parameter at the position with its written type.
		case parameter(Int, PHPType)
		/// Assigned from an expression.
		case value(Int)
		/// A value of the iterated expression.
		case element(Int)
		/// `['key' => $name] = …`: what is under the keys, nil for an unknown one, in the expression or its values.
		case part(Int, keys: [String?], ofElement: Bool)
		/// `$name[] = …` and `$name['key'] = …`.
		case added(Int, key: String?)

		/// Whether it leaves what was there before.
		var isAddition: Bool { if case .added = self { true } else { false } }
	}

	/// The definitions of `$name` before `use` in the body of `owner` that may be the one in
	/// effect, the latest first: down to the first that always runs. Then those that the next round of a
	/// loop around `use` brings back, with the token where the loop repeats. `path` leads to `use`.
	private func reachingDefinitions(of name: String, in owner: Int, before use: Int,
	                                 path usePath: [Int]) -> [(token: Int, definition: Definition, loop: Int?)] {
		let variable = "$" + name
		var all: [(token: Int, definition: Definition, node: Int)] = []
		let loops = loops(on: usePath, in: owner)
		let limit = max(use, loops.last.map { Int(tree.nodes[$0.node].endToken) } ?? use)
		func offer(_ token: Int, _ definition: Definition, _ node: Int) { all.append((token, definition, node)) }
		var stack = tree.children(of: owner)
		var skipped: [Range<Int>] = []
		var additions = 0
		while let node = stack.popLast() {
			let first = Int(tree.nodes[node].firstToken), end = Int(tree.nodes[node].endToken)
			guard first < limit else { continue }
			let kind = tree.nodes[node].kind
			if Self.functionKinds.contains(kind) || kind == .classBody {
				skipped.append(first..<end)
				continue
			}
			let children = tree.children(of: node)
			switch kind {
			case .parameterList:
				let documented = tree.documentation(of: owner)?.parameters[name]
				for (position, parameter) in children.enumerated() where tree.child(parameter, .variable).map({ tree.text(of: $0) }) == variable {
					var type = tree.writtenType(of: parameter)
					if let documented { type = type.refined(by: documented) }
					if tree.nodes[parameter].modifiers.contains(.variadic) { type = PHPType(element: type) }
					offer(Int(tree.nodes[parameter].firstToken), .parameter(position, type), parameter)
				}
				continue
			case .assignment where end <= limit && children.count == 2 && tree.text(of: children[0]) == variable
				&& ["=", "??="].contains(operatorText(after: children[0])):
				if let documented = tree.documentation(of: node)?.variable(name, unnamed: true) {
					offer(first, .written(documented), node)
				} else {
					offer(first, .value(children[1]), node)
				}
			case .assignment where end <= limit && children.count == 2 && operatorText(after: children[0]) == "=":
				let target = children[0]
				if tree.nodes[target].kind == .arrayAccess {
					let access = tree.children(of: target)
					guard additions < Self.maxElements, tree.nodes[access[0]].kind == .variable, tree.text(of: access[0]) == variable else { break }
					additions += 1
					offer(first, .added(children[1], key: access.count > 1 ? key(access[1]) : nil), node)
				} else if let keys = keys(to: variable, in: target) {
					offer(first, .part(children[1], keys: keys, ofElement: false), node)
				}
			case .foreachStatement where children.count > 2:
				// `as $value` or `as $key => $value`.
				let value = operatorText(after: children[1]) == "=>" && children.count > 3 ? children[2] : children[1]
				if tree.text(of: value).drop(while: { $0 == "&" }) == variable {
					offer(Int(tree.nodes[value].firstToken), .element(children[0]), value)
				} else if let keys = keys(to: variable, in: value) {
					offer(Int(tree.nodes[value].firstToken), .part(children[0], keys: keys, ofElement: true), value)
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
		let latest = all.reduce(start) { $1.token <= use ? max($0, $1.token) : $0 }
		for token in latest..<max(latest, min(use, tree.tokens.count))
		where tree.tokens[token].kind == .docComment && !skipped.contains(where: { $0.contains(token) }) {
			if let documented = PHPDocComment(tree.text(of: tree.tokens[token])).variable(name, unnamed: false) {
				offer(token, .written(documented), -1)
			}
		}
		all.sort { $0.token > $1.token }
		var reaching: [(token: Int, definition: Definition, loop: Int?)] = []
		var stop = -1, back: [(token: Int, definition: Definition, node: Int)] = []
		for found in all {
			// `foreach ($a->b as $a)` and `$a = $a->b` read `$a` before they define it.
			let isLater = found.token > use || found.node >= 0 && tree.nodes[found.node].kind == .assignment && Int(tree.nodes[found.node].endToken) > use
			let relation = isLater ? .exclusive : flow(of: found.node, to: usePath)
			if relation == .exclusive {
				back.append(found)
				continue
			}
			reaching.append((found.token, found.definition, nil))
			if relation == .always, !found.definition.isAddition {
				stop = found.token
				break
			}
		}
		for loop in loops where !back.isEmpty {
			// Every round defines it anew before `use`.
			if stop >= loop.start { break }
			let path = path(ofNode: loop.node), end = Int(tree.nodes[loop.node].endToken)
			var rest: [(token: Int, definition: Definition, node: Int)] = [], isReplaced = false
			for found in back {
				guard found.token >= loop.start, found.token < end else {
					rest.append(found)
					continue
				}
				let round = self.round(of: found.node, in: loop.node, path)
				guard round != .leaves else {
					rest.append(found)
					continue
				}
				if isReplaced, round != .continues { continue }
				reaching.append((found.token, found.definition, loop.start))
				if round == .always, !found.definition.isAddition { isReplaced = true }
			}
			back = rest
		}
		return reaching
	}

	// MARK: Loops

	/// The loops whose repeated part holds the end of `path`, the innermost first, with the token where that part starts.
	private func loops(on path: [Int], in owner: Int) -> [(node: Int, start: Int)] {
		guard let from = path.lastIndex(of: owner), let use = path.last.map({ Int(tree.nodes[$0].firstToken) }) else { return [] }
		return path[from...].reversed().compactMap { node in
			guard let start = repeats(node), start <= use else { return nil }
			return (node, start)
		}
	}

	/// Where the repeated part of a loop starts, nil for another node.
	private func repeats(_ node: Int) -> Int? {
		let first = Int(tree.nodes[node].firstToken)
		switch tree.nodes[node].kind {
		case .whileStatement, .doWhile: return first
		case .foreachStatement: return tree.children(of: node).first.map { Int(tree.nodes[$0].endToken) }
		case .forStatement: return (first..<Int(tree.nodes[node].endToken)).first { tree.text(of: tree.tokens[$0]) == ";" }
		default: return nil
		}
	}

	/// What a definition means for the next round of the loop: it always runs, may be skipped, goes on with
	/// the next round at once, or leaves the loop.
	private enum Round { case always, sometimes, continues, leaves }

	private func round(of node: Int, in loop: Int, _ loopPath: [Int]) -> Round {
		let path = path(ofNode: node)
		guard path.count > loopPath.count else { return .sometimes }
		var conditional = false
		for index in loopPath.count..<path.count {
			if let exit = exit(of: path[index]), !path[loopPath.count...index].contains(where: { tree.nodes[$0].kind == .tryStatement }) {
				let inner = path[loopPath.count...index].last { repeats($0) != nil || tree.nodes[$0].kind == .switchStatement }
				switch exit {
				case .function: return .leaves
				case .loop where inner == nil: return .leaves
				case .round where inner == nil: return .continues
				default: break
				}
			}
			// The value of `foreach` is there in every round.
			if index == loopPath.count, tree.nodes[loop].kind != .forStatement, path[index] != tree.children(of: loop).last || tree.nodes[loop].kind == .doWhile { continue }
			if index > loopPath.count, isConditional(parent: path[index - 1], child: path[index]) { conditional = true }
		}
		return conditional ? .sometimes : .always
	}

	/// What a block ends with: `return` or `throw`, `break`, `continue`.
	private enum Exit { case function, loop, round }

	private func exit(of node: Int) -> Exit? {
		guard tree.nodes[node].kind == .block, let last = tree.children(of: node).last else { return nil }
		switch tree.nodes[last].kind {
		case .returnStatement: return .function
		// `break 2` is left alone.
		case .breakStatement: return tree.children(of: last).isEmpty ? .loop : nil
		case .continueStatement: return tree.children(of: last).isEmpty ? .round : nil
		case .expressionStatement: return tree.children(of: last).first.map { tree.nodes[$0].kind == .throwExpression } == true ? .function : nil
		default: return nil
		}
	}

	/// The keys that lead to `variable` in the target of a destructuring.
	private func keys(to variable: String, in target: Int, depth: Int = 0) -> [String?]? {
		guard depth < 4, [.arrayLiteral, .listExpression].contains(tree.nodes[target].kind) else { return nil }
		for (position, element) in tree.children(of: target).enumerated() {
			let parts = tree.children(of: element)
			guard let value = parts.last else { continue }
			let key = parts.count > 1 ? key(parts[0]) : String(position)
			if tree.nodes[value].kind == .variable {
				if tree.text(of: value) == variable { return [key] }
			} else if let rest = keys(to: variable, in: value, depth: depth + 1) {
				return [key] + rest
			}
		}
		return nil
	}

	/// A type written inside the code, where the templates of the class and functions around are what they are at least.
	mutating func resolved(_ type: PHPType) -> PHPType {
		let owner = enclosingType()
		let declaring = chain.filter {
			[.function, .method, .classDeclaration, .interfaceDeclaration, .traitDeclaration].contains(tree.nodes[$0].kind)
		}
		let key = declaring.last ?? 0
		let known = templates[key] ?? {
			var names: [String: PHPType] = [:], bounds: [String: PHPType] = [:]
			for node in declaring {
				let declared = PHPGenerics.names(in: tree.documentation(of: node), suffix: "", scope: scope, owner: owner, outer: names)
				names = declared.names
				for template in declared.templates { bounds[template.key] = template.bound }
			}
			return (names, bounds)
		}()
		templates[key] = known
		return type.resolved(in: scope, owner: owner, names: known.names).replacing(known.bounds).withoutTemplates
	}

	// MARK: Flow

	private enum Relation { case always, sometimes, exclusive }

	/// Parent of every node, built on first use.
	mutating func prepareFlow() {
		guard parents.isEmpty else { return }
		parents = Array(repeating: -1, count: tree.nodes.count)
		for node in tree.nodes.indices {
			var child = Int(tree.nodes[node].firstChild)
			while tree.nodes.indices.contains(child) {
				parents[child] = Int32(node)
				child = Int(tree.nodes[child].nextSibling)
			}
			if let check = check(node) { asked.insert(check.subject) }
			let first = Int(tree.nodes[node].firstChild)
			guard first >= 0 else { continue }
			if tree.nodes[node].kind == .matchExpression, let subject = classSubject(first) { asked.insert(subject) }
			if tree.nodes[node].kind == .assignment, tree.nodes[first].kind != .variable {
				assigned[tree.text(of: first), default: []].append(Int(tree.nodes[first].firstToken))
			}
		}
	}

	/// The nodes from the root down to the deepest one covering `token`.
	func path(ofToken token: Int) -> [Int] {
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
		for index in shared..<definition.count {
			// A branch that ends with `return` or goes to the next round does not get to the code after it.
			guard let exit = exit(of: definition[index]), !definition[..<index].contains(where: { tree.nodes[$0].kind == .tryStatement }) else { continue }
			let target = definition[..<index].lastIndex { repeats($0) != nil || tree.nodes[$0].kind == .switchStatement }
			if exit == .function || target.map({ $0 < shared && repeats(definition[$0]) != nil }) == true { return .exclusive }
		}
		for index in shared..<definition.count where isConditional(parent: definition[index - 1], child: definition[index]) {
			// Inside the loop its value is there.
			if index == shared, kind == .foreachStatement, b == tree.children(of: parent).last { continue }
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

	/// What a check around says the class is, and the token where the check ends.
	private struct Checked {
		var classes: [String]
		var end: Int
	}

	/// The type of a property or an element whose class was checked.
	private mutating func checkedType(of node: Int, before use: Int) -> PHPType? {
		prepareFlow()
		guard !asked.isEmpty else { return nil }
		let text = tree.text(of: node)
		guard asked.contains(text) else { return nil }
		let owner = chain.last { Self.functionKinds.contains(tree.nodes[$0].kind) } ?? 0
		guard let checked = narrowed(text, path: path(ofToken: use), owner: owner), checked.end <= use else { return nil }
		if assigned[text]?.contains(where: { $0 > checked.end && $0 < use }) == true { return nil }
		return PHPType(classes: checked.classes)
	}

	/// The classes `subject` is known to be at `path`, from checks around it. Nil when there are none.
	private mutating func narrowed(_ subject: String, path: [Int], owner: Int) -> Checked? {
		guard let start = path.firstIndex(of: owner) else { return nil }
		var i = path.count - 1
		while i > start {
			let child = path[i], parent = path[i - 1]
			i -= 1
			let siblings = tree.children(of: parent)
			guard let position = siblings.firstIndex(of: child) else { continue }
			var found: [String]?
			var condition = siblings[0]
			switch tree.nodes[parent].kind {
			case .ifStatement where position > 0:
				let clause = tree.nodes[child].kind
				found = narrows(siblings[0], subject, positive: clause != .elseIfClause && clause != .elseClause)
			case .elseIfClause where position > 0, .whileStatement where position > 0:
				found = narrows(siblings[0], subject, positive: true)
			case .ternary where siblings.count > 2 && position > 0:
				found = narrows(siblings[0], subject, positive: position == 1)
			case .binary where position > 0:
				let op = operatorText(after: siblings[0]).lowercased()
				guard ["&&", "and", "||", "or"].contains(op) else { break }
				for earlier in siblings[..<position] {
					found = narrows(earlier, subject, positive: op == "&&" || op == "and")
					if found != nil { break }
				}
			case .matchArm where position > 0 && position == siblings.count - 1 && i > 0:
				found = matched(siblings[..<position], by: path[i - 1], subject)
				condition = siblings[position - 1]
			case .block, .file:
				// A check that leaves the block when it fails holds for what follows.
				for earlier in siblings[..<position].reversed() {
					if let left = leavingCondition(earlier) ?? assertion(earlier) {
						found = narrows(left.node, subject, positive: left.positive)
						condition = left.node
						if found != nil { break }
					}
				}
			default: break
			}
			if let found { return Checked(classes: found, end: Int(tree.nodes[condition].endToken)) }
		}
		return nil
	}

	/// `match (true) { $x instanceof A => …}` and `match ($x::class) { A::class => …}`.
	private mutating func matched(_ conditions: ArraySlice<Int>, by match: Int, _ subject: String) -> [String]? {
		guard tree.nodes[match].kind == .matchExpression, let value = tree.children(of: match).first else { return nil }
		let isTrue = tree.text(of: value).lowercased() == "true"
		guard isTrue || classSubject(value) == subject else { return nil }
		var all: [String] = []
		for condition in conditions {
			guard let classes = isTrue ? narrows(condition, subject, positive: true) : className(condition) else { return nil }
			all += classes
		}
		return all
	}

	/// `X` of `X::class` and `get_class(X)`.
	private func classSubject(_ node: Int) -> String? {
		let children = tree.children(of: node)
		guard children.count > 1 else { return nil }
		switch tree.nodes[node].kind {
		case .classConstFetch where tree.nodes[children[0]].kind != .name && tree.text(of: children[1]).lowercased() == "class":
			return tree.text(of: children[0])
		case .call where tree.text(of: children[0]).lowercased().hasSuffix("get_class"):
			return tree.children(of: children[1]).first.map(checkedText)
		default: return nil
		}
	}

	/// `Foo::class`.
	private mutating func className(_ node: Int) -> [String]? {
		let children = tree.children(of: node)
		guard tree.nodes[node].kind == .classConstFetch, children.count > 1, tree.nodes[children[0]].kind == .name,
		      tree.text(of: children[1]).lowercased() == "class" else { return nil }
		return classNames(tree.text(of: children[0]))
	}

	/// The checked expression, the variable of `($x = f()) instanceof A`.
	private func checkedText(_ node: Int) -> String {
		var node = node
		while [.parenthesized, .assignment].contains(tree.nodes[node].kind), let inner = tree.children(of: node).first { node = inner }
		return tree.text(of: node)
	}

	/// What the condition asks the class of, and the node that names the class.
	private func check(_ node: Int) -> (subject: String, name: Int)? {
		let children = tree.children(of: node)
		guard children.count > 1 else { return nil }
		switch tree.nodes[node].kind {
		case .binary:
			switch operatorText(after: children[0]).lowercased() {
			case "instanceof": return (checkedText(children[0]), children[1])
			case "===", "==":
				if let subject = classSubject(children[0]) { return (subject, children[1]) }
				return classSubject(children[1]).map { ($0, children[0]) }
			default: return nil
			}
		case .call:
			let name = PHPNameScope.plain(tree.text(of: children[0])).lowercased()
			let arguments = tree.children(of: children[1])
			guard ["is_a", "is_subclass_of"].contains(name), arguments.count > 1 else { return nil }
			return (checkedText(arguments[0]), arguments[1])
		default: return nil
		}
	}

	/// The classes `subject` is when the condition `node` is true or false. Nil when it does not say.
	private mutating func narrows(_ node: Int, _ subject: String, positive: Bool) -> [String]? {
		let children = tree.children(of: node)
		if let check = check(node) {
			guard positive, check.subject == subject else { return nil }
			return tree.nodes[check.name].kind == .name ? classNames(tree.text(of: check.name)) : className(check.name)
		}
		switch tree.nodes[node].kind {
		case .parenthesized:
			return children.first.flatMap { narrows($0, subject, positive: positive) }
		case .unary where tree.text(of: node).hasPrefix("!"):
			return children.first.flatMap { narrows($0, subject, positive: !positive) }
		case .binary where children.count > 1:
			switch operatorText(after: children[0]).lowercased() {
			case "&&", "and":
				guard positive else { return nil }
				for child in children { if let result = narrows(child, subject, positive: true) { return result } }
				return nil
			case "||", "or":
				if !positive {
					for child in children { if let result = narrows(child, subject, positive: false) { return result } }
					return nil
				}
				// `$x instanceof A || $x instanceof B`: one of them.
				var all: [String] = []
				for child in children {
					guard let result = narrows(child, subject, positive: true) else { return nil }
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
	func operatorText(after node: Int) -> String {
		var i = Int(tree.nodes[node].endToken)
		while i < tree.tokens.count, tree.tokens[i].isTrivia { i += 1 }
		return i < tree.tokens.count ? tree.text(of: tree.tokens[i]) : ""
	}
}
