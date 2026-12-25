/// Follows the variables of one function in the order the code runs, to find those read without a value.
/// Whatever could give a variable a value counts as doing so: a call of something not known may take it by
/// reference, and code under a condition may know that the variable has one.
nonisolated struct PHPVariableFlow {
	/// What is known of a function that is called, by the node of the call.
	struct Callee {
		let accepts: PHPNative.Parameters
		let gives: PHPNative
	}

	struct Result {
		/// Reads of variables without any value, and of those with one only in some branches.
		var missing: [Int] = []
		var partial: [Int] = []
		/// The variables the code gives values to, without parameters.
		var assigned: Set<String> = []
	}

	private struct State {
		var defined: Set<String> = []
		/// With a value in some of the branches before.
		var partial: Set<String> = []
		/// Not known, never reported.
		var assumed: Set<String> = []

		/// Code under a condition, which may be the one that gave the value.
		var guarded: State { State(defined: defined, partial: [], assumed: assumed.union(partial)) }
	}

	private enum Outcome { case goes, mayEnd, ends }

	private static let maxDepth = 150
	private static let predefined: Set<String> = ["$this", "$GLOBALS", "$argc", "$argv", "$http_response_header", "$php_errormsg"]
	private static let skipped: Set<PHPNodeKind> = [
		.function, .classDeclaration, .interfaceDeclaration, .traitDeclaration, .enumDeclaration, .classBody, .inlineHTML, .emptyStatement, .attributeGroup,
	]

	private let tree: PHPSyntaxTree
	private let callees: [Int: Callee]
	private var state = State()
	private var result = Result()
	private var early: [Int] = []
	private var reported: Set<String> = []
	/// Names asked about by `isset`, or described by a comment.
	private var excused: Set<String> = []
	/// Parameters of the arrow functions around.
	private var shadowed: [Set<String>] = []
	private var loops = 0
	/// Loops and `switch`, whose rounds and cases depend on each other.
	private var uncertain = 0
	private var depth = 0
	private var failed = false

	/// Nil when the code hides what it does with variables.
	static func follow(_ function: Int, in tree: PHPSyntaxTree, callees: [Int: Callee]) -> Result? {
		guard let body = tree.child(function, .block) else { return nil }
		var flow = PHPVariableFlow(tree: tree, callees: callees)
		for list in [tree.child(function, .parameterList), tree.child(function, .closureUse)].compactMap(\.self) {
			flow.state.defined.formUnion(flow.names(in: list))
		}
		// What a closure takes by reference is changed from outside.
		if let use = tree.child(function, .closureUse) {
			for reference in tree.children(of: use, .unary) { flow.result.assigned.formUnion(flow.names(in: reference)) }
		}
		flow.readComments(of: function)
		_ = flow.run(body)
		guard !flow.failed else { return nil }
		flow.result.missing += flow.early.filter { !flow.result.assigned.contains(tree.text(of: $0)) }
		flow.result.missing.removeAll { flow.excused.contains(tree.text(of: $0)) }
		flow.result.partial.removeAll { flow.excused.contains(tree.text(of: $0)) }
		return flow.result
	}

	private init(tree: PHPSyntaxTree, callees: [Int: Callee]) {
		self.tree = tree
		self.callees = callees
	}

	/// `@var Type $name` says that the variable is there.
	private mutating func readComments(of function: Int) {
		for token in tree.tokens[Int(tree.nodes[function].firstToken)..<Int(tree.nodes[function].endToken)] where token.kind == .docComment {
			let text = tree.text(of: token)
			guard text.contains("@var") else { continue }
			for word in text.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "_" || $0 == "$") }) where word.hasPrefix("$") { excused.insert(String(word)) }
		}
	}

	// MARK: Statements

	private mutating func run(_ nodes: some Sequence<Int>) -> Outcome {
		var outcome = Outcome.goes
		for node in nodes {
			outcome = run(node)
			if outcome == .ends || failed { return .ends }
		}
		return outcome
	}

	private mutating func run(_ node: Int) -> Outcome {
		guard depth < Self.maxDepth, !failed else {
			failed = true
			return .ends
		}
		depth += 1
		defer { depth -= 1 }
		let children = tree.children(of: node), kind = tree.nodes[node].kind
		if Self.skipped.contains(kind) { return .goes }
		switch kind {
		case .block: return run(children)
		case .ifStatement: return runIf(children)
		case .tryStatement: return runTry(children)
		case .whileStatement, .doWhile, .forStatement: repeated { flow in _ = flow.run(children) }
		case .foreachStatement: runForeach(children)
		case .switchStatement: runSwitch(children)
		case .returnStatement, .breakStatement, .continueStatement:
			children.forEach { read($0) }
			return .ends
		case .expressionStatement:
			guard let expression = children.first else { return .goes }
			read(expression)
			return outcome(of: expression)
		case .global: children.forEach { define($0) }
		case .staticVariables: children.forEach { tree.nodes[$0].kind == .variable ? define($0) : read($0) }
		case .unset: excused.formUnion(names(in: node))
		case .declare: return run(children.filter { tree.nodes[$0].kind != .constElement })
		case .goto, .label, .haltCompiler, .error: failed = true
		default: read(node)
		}
		return .goes
	}

	/// A call may never come back, as `redirect()` of a presenter does.
	private func outcome(of expression: Int) -> Outcome {
		switch tree.nodes[expression].kind {
		case .throwExpression: return .ends
		case .name: return ["exit", "die"].contains(tree.text(of: expression).lowercased()) ? .ends : .goes
		case .call:
			if let name = tree.children(of: expression).first, ["exit", "die"].contains(tree.text(of: name).lowercased()) { return .ends }
		case .methodCall, .staticCall: break
		default: return .goes
		}
		return callees[expression]?.gives == .never ? .ends : .mayEnd
	}

	private mutating func runIf(_ children: [Int]) -> Outcome {
		guard let condition = children.first else { return .goes }
		read(condition)
		let clauses = children.dropFirst().filter { [.elseIfClause, .elseClause].contains(tree.nodes[$0].kind) }
		let base = state
		var branches: [(state: State, outcome: Outcome)] = [], hasElse = false
		func body(_ part: some Sequence<Int>, _ flow: inout Self) {
			let outcome = flow.run(part)
			branches.append((flow.state, outcome))
		}
		state = base.guarded
		// What the conditions give values to is there for all that follow.
		var tested = state
		body(children.dropFirst().filter { !clauses.contains($0) }, &self)
		for clause in clauses {
			var parts = tree.children(of: clause)[...]
			state = tested
			if tree.nodes[clause].kind == .elseIfClause {
				if let condition = parts.popFirst() { read(condition) }
				tested = state
			} else {
				hasElse = true
			}
			body(parts, &self)
		}
		if !hasElse { branches.append((tested, .goes)) }
		return join(branches, from: base)
	}

	/// The code after the branches.
	private mutating func join(_ branches: [(state: State, outcome: Outcome)], from base: State) -> Outcome {
		let live = branches.filter { $0.outcome != .ends }
		state = base
		guard let first = live.first else { return .ends }
		// What a branch that may end leaves out may be there anyway.
		let sure = live.filter { $0.outcome == .goes }
		let always = sure.dropFirst().reduce(sure.first?.state.defined ?? live.reduce(into: first.state.defined) { $0.formUnion($1.state.defined) }) { $0.intersection($1.state.defined) }
		let anywhere = live.reduce(into: Set<String>()) { $0.formUnion($1.state.defined); $0.formUnion($1.state.partial) }
		state.defined.formUnion(always)
		for branch in live { state.assumed.formUnion(branch.state.assumed.subtracting(base.partial)) }
		// A branch that left may have been the one without the value.
		if branches.contains(where: { $0.outcome != .goes }) {
			state.assumed.formUnion(state.partial)
			state.partial = []
		}
		for name in anywhere.subtracting(state.defined) {
			// Two conditions that give a value may cover everything together.
			if uncertain > 0 || base.partial.contains(name) { state.assumed.insert(name) } else { state.partial.insert(name) }
		}
		state.partial.subtract(state.defined.union(state.assumed))
		return sure.isEmpty ? .mayEnd : .goes
	}

	private mutating func runTry(_ children: [Int]) -> Outcome {
		guard let body = children.first else { return .goes }
		let base = state
		var branches: [(state: State, outcome: Outcome)] = []
		state = base.guarded
		let outcome = run(body)
		branches.append((state, outcome))
		var caught = base.guarded
		caught.assumed.formUnion(result.assigned)
		for clause in children.dropFirst() where tree.nodes[clause].kind == .catchClause {
			state = caught
			if let variable = tree.child(clause, .variable) { define(variable) }
			let block = tree.children(of: clause, .block)
			var outcome = Outcome.goes
			let own = assigned { outcome = $0.run(block) }
			// Only what the block itself gives no value to is missing after it.
			var after = state
			after.assumed = base.assumed.union(own)
			branches.append((after, outcome))
		}
		let ended = join(branches, from: base)
		if let last = children.last, tree.nodes[last].kind == .finallyClause, let block = tree.child(last, .block) {
			let after = state
			state = after.guarded
			state.assumed.formUnion(result.assigned)
			let outcome = run(block)
			let defined = state.defined
			state = after
			state.defined.formUnion(defined)
			state.partial.subtract(defined)
			if outcome == .ends { return .ends }
		}
		return ended
	}

	private mutating func runForeach(_ children: [Int]) {
		guard children.count > 2 else { return }
		read(children[0])
		let bodyAt = word(after: children[1]) == "=>" ? 3 : 2
		repeated { flow in
			children[1..<min(bodyAt, children.count)].forEach { flow.define($0) }
			_ = flow.run(children.dropFirst(bodyAt))
		}
	}

	/// What the body gives values to has them afterwards, its number of rounds is not known.
	private mutating func repeated(_ body: (inout Self) -> Void) {
		loops += 1
		jumping(body)
		loops -= 1
	}

	/// `break` and `continue` take along what has a value there.
	private mutating func jumping(_ body: (inout Self) -> Void) {
		uncertain += 1
		let own = assigned { $0.conditional(body) }
		uncertain -= 1
		state.assumed.formUnion(own)
		state.partial.subtract(own)
	}

	/// What the code gives values to, also when code before did so.
	private mutating func assigned(_ body: (inout Self) -> Void) -> Set<String> {
		let before = result.assigned
		result.assigned = []
		body(&self)
		defer { result.assigned.formUnion(before) }
		return result.assigned
	}

	private mutating func runSwitch(_ children: [Int]) {
		guard let subject = children.first else { return }
		read(subject)
		for clause in children.dropFirst() {
			jumping { flow in
				var parts = flow.tree.children(of: clause)[...]
				if flow.tree.nodes[clause].kind == .caseClause, let value = parts.popFirst() { flow.read(value) }
				_ = flow.run(parts)
			}
		}
	}

	/// Code that may not run. What it gives values to counts as having them.
	private mutating func conditional(_ body: (inout Self) -> Void) {
		let before = state
		state = before.guarded
		body(&self)
		let after = state
		state = before
		state.defined.formUnion(after.defined)
		state.assumed.formUnion(after.assumed.union(after.partial).subtracting(before.partial))
		state.partial.subtract(after.defined)
	}

	// MARK: Expressions

	private mutating func read(_ node: Int) {
		guard depth < Self.maxDepth, !failed else { return failed = true }
		depth += 1
		defer { depth -= 1 }
		let children = tree.children(of: node), kind = tree.nodes[node].kind
		if Self.skipped.contains(kind) { return }
		switch kind {
		case .variable: readVariable(node)
		case .dynamicVariable, .error: failed = true
		case .assignment: assign(children)
		case .binary:
			guard let first = children.first else { return }
			let sign = word(after: first)
			if sign == "??" { excused.formUnion(names(in: first)) }
			read(first)
			guard ["??", "&&", "||", "and", "or"].contains(sign) else { return children.dropFirst().forEach { read($0) } }
			conditional { flow in children.dropFirst().forEach { flow.read($0) } }
			if sign == "??" { children.dropFirst().dropLast().forEach { excused.formUnion(names(in: $0)) } }
		case .ternary, .matchExpression:
			children.first.map { read($0) }
			for branch in children.dropFirst() { conditional { $0.read(branch) } }
		case .unary:
			let sign = tree.text(of: tree.tokens[Int(tree.nodes[node].firstToken)])
			if sign == "@" { excused.formUnion(names(in: node)) }
			children.forEach { sign == "&" ? define($0) : read($0) }
		case .staticPropertyFetch:
			// `Foo::$name` is not the variable.
			children.first.map { read($0) }
			children.dropFirst().filter { tree.nodes[$0].kind != .variable }.forEach { read($0) }
		case .closure:
			for used in tree.child(node, .closureUse).map(tree.children(of:)) ?? [] { read(used) }
		case .arrowFunction:
			guard let body = children.last else { return }
			shadowed.append(tree.child(node, .parameterList).map(names(in:)) ?? [])
			conditional { $0.read(body) }
			shadowed.removeLast()
		case .anonymousClass: tree.child(node, .argumentList).map { pass($0, to: nil) }
		case .call:
			if let name = children.first, ["isset", "empty"].contains(tree.text(of: name).lowercased()) { return excused.formUnion(names(in: node)) }
			fallthrough
		case .methodCall, .staticCall, .newExpression, .cloneExpression:
			for child in children {
				if tree.nodes[child].kind == .argumentList { pass(child, to: callees[node]) } else { read(child) }
			}
		default: children.forEach { read($0) }
		}
	}

	private mutating func readVariable(_ node: Int) {
		let name = tree.text(of: node)
		guard !state.defined.contains(name), !state.assumed.contains(name), !Self.predefined.contains(name), !name.hasPrefix("$_"),
		      !shadowed.contains(where: { $0.contains(name) }), reported.insert(name).inserted else { return }
		if state.partial.contains(name) {
			result.partial.append(node)
		} else if loops > 0 {
			// A former round may have given it one.
			early.append(node)
		} else {
			result.missing.append(node)
		}
	}

	private mutating func assign(_ children: [Int]) {
		guard children.count == 2 else { return children.forEach { read($0) } }
		switch word(after: children[0]) {
		case "=": read(children[1])
		case "??=":
			excused.formUnion(names(in: children[0]))
			conditional { $0.read(children[1]) }
		default:
			if tree.nodes[children[0]].kind == .variable { read(children[0]) }
			read(children[1])
		}
		define(children[0])
	}

	/// Arguments that may be taken by reference get a value.
	private mutating func pass(_ list: Int, to callee: Callee?) {
		for (position, argument) in tree.children(of: list).enumerated() {
			var value = argument, type = callee?.accepts[position] ?? []
			if tree.nodes[argument].kind == .argument {
				guard let last = tree.children(of: argument).last else { continue }
				value = last
				type = tree.nodes[argument].modifiers.contains(.variadic) ? .any : []
			}
			var root = value
			while tree.nodes[root].kind == .arrayAccess, let base = tree.children(of: root).first { root = base }
			if tree.nodes[root].kind == .variable, type.isEmpty || type.contains(.byReference) {
				define(value)
			} else {
				read(value)
			}
		}
	}

	private mutating func define(_ target: Int) {
		guard depth < Self.maxDepth, !failed else { return failed = true }
		depth += 1
		defer { depth -= 1 }
		let children = tree.children(of: target)
		switch tree.nodes[target].kind {
		case .variable:
			let name = tree.text(of: target)
			guard !shadowed.contains(where: { $0.contains(name) }) else { return }
			state.defined.insert(name)
			state.partial.remove(name)
			result.assigned.insert(name)
		case .arrayAccess:
			children.first.map { define($0) }
			children.dropFirst().forEach { read($0) }
		case .arrayLiteral, .listExpression: children.forEach { define($0) }
		case .arrayElement:
			children.dropLast().forEach { read($0) }
			children.last.map { define($0) }
		case .unary, .parenthesized: children.forEach { define($0) }
		default: read(target)
		}
	}

	// MARK: Tokens

	/// All variables written in the node.
	private func names(in node: Int) -> Set<String> {
		Set(tree.tokens[Int(tree.nodes[node].firstToken)..<Int(tree.nodes[node].endToken)].filter { $0.kind == .variable }.map(tree.text(of:)))
	}

	private func word(after node: Int) -> String {
		var i = Int(tree.nodes[node].endToken)
		while i < tree.tokens.count, tree.tokens[i].isTrivia { i += 1 }
		return i < tree.tokens.count ? tree.text(of: tree.tokens[i]).lowercased() : ""
	}
}
