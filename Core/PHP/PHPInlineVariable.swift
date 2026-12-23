/// Puts the value of a local variable where the variable is used and removes the assignment: the
/// opposite of `PHPExtractVariable`. A value made of literals, constants and variables that do not
/// change later may go to several places. Anything else (calls, properties, array items) only to one
/// place in the very next statement, where it still runs first.
nonisolated public struct PHPInlineVariable: Sendable {
	public enum Refusal: Error, Equatable {
		/// No local variable of a function here.
		case noVariable
		/// Not exactly one plain assignment, or changed later.
		case notOnce
		/// Used by reference, by a closure, in a string or by its name.
		case reference
		/// Used before the assignment or outside its block.
		case outside
		/// Moving the value could change it or the order of effects.
		case order
		case unused
		/// A comment in the assignment would be lost.
		case comment
	}

	/// In file order.
	public let edits: [(range: Range<Int>, text: String)]

	/// `read` gives a file's current text, to see which functions take their arguments by reference.
	public static func prepare(at offset: Int, source: [UInt8], path: String, index: PHPIndex,
	                           read: @escaping (String) -> [UInt8]?) throws -> PHPInlineVariable {
		let tree = PHPParser.parse(source)
		var finder = PHPDefinition(index: index, path: path, unsaved: read, tree: tree)
		finder.parsed[path] = PHPSymbolCollector.symbols(in: tree)
		// Other files may use the variables of a script.
		guard let local = finder.localScope(at: offset), local.owner != 0 else { throw Refusal.noVariable }
		var inline = PHPInlining(tree: tree, walk: PHPExtractVariable.Walk(tree), finder: finder, owner: local.owner, read: read)
		return PHPInlineVariable(edits: try inline.edits(of: local))
	}

	/// Whole lines when nothing else is on them, else the range with the spaces after it.
	static func removal(of range: Range<Int>, in source: [UInt8]) -> Range<Int> {
		func isSpace(_ byte: UInt8) -> Bool { byte == 32 || byte == 9 }
		var start = range.lowerBound, end = range.upperBound
		while start > 0, isSpace(source[start - 1]) { start -= 1 }
		while end < source.count, isSpace(source[end]) || source[end] == 13 { end += 1 }
		let startsLine = start == 0 || source[start - 1] == 10
		if startsLine, end == source.count || source[end] == 10 { return start..<min(end + 1, source.count) }
		end = range.upperBound
		while end < source.count, isSpace(source[end]) { end += 1 }
		return range.lowerBound..<end
	}
}

/// How the variables of one function are used, and where a value may stand instead of one.
nonisolated struct PHPInlining {
	typealias Refusal = PHPInlineVariable.Refusal

	let tree: PHPSyntaxTree
	let walk: PHPExtractVariable.Walk
	var finder: PHPDefinition
	let owner: Int
	let read: (String) -> [UInt8]?

	/// How a variable is used at one place.
	enum Use { case read, written, reference }

	private static let containers: Set<PHPNodeKind> = [.block, .caseClause, .defaultClause]
	private static let functions: Set<PHPNodeKind> = [.function, .method, .closure, .arrowFunction, .anonymousClass]
	private static let chain: Set<PHPNodeKind> = [.arrayAccess, .propertyFetch]
	/// They read or make variables by name.
	private static let byName: Set<String> = [
		"compact", "extract", "get_defined_vars", "parse_str", "eval", "include", "include_once", "require", "require_once",
	]

	mutating func edits(of local: PHPDefinition.LocalScope) throws -> [(range: Range<Int>, text: String)] {
		let variable = local.variable
		let diagnosed = walk.span(owner)
		if tree.diagnostics.contains(where: { Int($0.start) <= diagnosed.upperBound && Int($0.end) >= diagnosed.lowerBound }) {
			throw Refusal.noVariable
		}
		let places = nodes(of: variable, finder.localUsages(of: local))
		try refuseNames(variable, besides: places)

		var assignments: [Int] = [], uses: [Int] = []
		for place in places {
			if tree.nodes[walk.parents[place]].kind == .parameter { throw Refusal.notOnce }
			switch use(of: place) {
			case .read: uses.append(place)
			case .reference: throw Refusal.reference
			case .written: assignments.append(place)
			}
		}
		guard assignments.count == 1 else { throw Refusal.notOnce }
		let assignment = walk.parents[assignments[0]], statement = walk.parents[assignment]
		let parts = tree.children(of: assignment)
		guard tree.nodes[assignment].kind == .assignment, parts.count == 2, parts[0] == assignments[0],
		      tokenAfter(parts[0]).map({ tree.text(of: $0) }) == "=",
		      tree.nodes[statement].kind == .expressionStatement else { throw Refusal.notOnce }
		let block = walk.parents[statement], value = parts[1]
		guard Self.containers.contains(tree.nodes[block].kind), text(walk.span(statement)).hasSuffix(";") else { throw Refusal.notOnce }
		if tree.children(of: value).isEmpty, tree.text(of: value) == variable { throw Refusal.notOnce }
		guard !uses.isEmpty else { throw Refusal.unused }

		let valueSpan = walk.span(value), whole = walk.span(statement)
		guard !tree.tokens.contains(where: { token in
			(token.kind == .comment || token.kind == .docComment) && Int(token.start) >= whole.lowerBound
				&& Int(token.end) <= whole.upperBound && !(Int(token.start) >= valueSpan.lowerBound && Int(token.end) <= valueSpan.upperBound)
		}) else { throw Refusal.comment }

		for place in uses {
			guard walk.span(place).lowerBound > whole.upperBound, isInside(place, block) else { throw Refusal.outside }
			try checkPlace(place, value: value)
		}
		if !(try isStable(value, after: whole.upperBound, uses: uses)) { try checkNext(uses, statement: statement, value: value) }

		var removed = PHPInlineVariable.removal(of: withComment(whole, variable), in: tree.source)
		// No empty line stays at the start of the block or next to another one.
		let before = tree.source[..<removed.lowerBound].reversed().drop { [9, 13, 32].contains($0) }
		if before.first == 10, let last = before.dropFirst().first(where: { ![9, 13, 32].contains($0) }), last == 10 || last == UInt8(ascii: "{") {
			let rest = tree.source[removed.upperBound...].prefix { [9, 13, 32].contains($0) }
			if rest.endIndex < tree.source.count, tree.source[rest.endIndex] == 10 { removed = removed.lowerBound..<(rest.endIndex + 1) }
		}
		var edits = [(range: removed, text: "")]
		let written = text(valueSpan)
		for place in uses {
			edits.append((walk.span(place), needsParentheses(value, at: place) ? "(\(written))" : written))
		}
		return edits.sorted { $0.range.lowerBound < $1.range.lowerBound }
	}

	// MARK: Uses

	private func nodes(of variable: String, _ usages: [PHPUsages.Usage]) -> [Int] {
		let starts = Set(usages.map { Int($0.range.lowerBound) - 1 })
		return tree.nodes.indices.filter {
			tree.nodes[$0].kind == .variable && starts.contains(walk.span($0).lowerBound) && tree.text(of: $0) == variable
		}
	}

	/// Refuses scopes that reach variables by name and strings with the variable in a form the tree does not split.
	func refuseNames(_ variable: String, besides places: [Int]) throws {
		let known = Set(places.map { walk.span($0).lowerBound })
		let wanted = Array(variable.utf8), braced = Array("${\(variable.dropFirst())".utf8)
		let node = tree.nodes[owner]
		var previous = ""
		for token in tree.tokens[Int(node.firstToken)..<Int(node.endToken)] where !token.isTrivia {
			let written = tree.text(of: token)
			defer { previous = written }
			if token.kind != .variable, !["->", "?->", "::", "function"].contains(previous) {
				var word = written.lowercased()
				if word.hasPrefix("\\") { word.removeFirst() }
				if Self.byName.contains(word) { throw Refusal.reference }
			}
			guard token.kind != .variable else { continue }
			let bytes = tree.source[Int(token.start)..<Int(token.end)]
			for at in bytes.indices where bytes[at] == UInt8(ascii: "$") && !known.contains(at) {
				if bytes[at...].starts(with: braced) { throw Refusal.reference }
				let end = at + wanted.count
				if bytes[at...].starts(with: wanted), end == bytes.endIndex || !Self.isWord(bytes[end]) { throw Refusal.reference }
			}
		}
		for index in tree.nodes.indices where tree.nodes[index].kind == .dynamicVariable && isInside(index, owner) {
			throw Refusal.reference
		}
		for index in tree.nodes.indices where [.goto, .label].contains(tree.nodes[index].kind) && isInside(index, owner) {
			throw Refusal.order
		}
	}

	private static func isWord(_ byte: UInt8) -> Bool {
		byte == 95 || byte >= 0x80 || (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
	}

	func use(of place: Int) -> Use {
		if isReference(place) { return .reference }
		var child = place, parent = walk.parents[child]
		if tree.nodes[parent].kind == .closureUse {
			return tree.text(of: place).hasPrefix("&") || tokenBefore(place).map { tree.text(of: $0) } == "&" ? .reference : .read
		}
		// `$x[] = 1` and `[$x, $y] = …` write it as well.
		while parent >= 0 {
			let kind = tree.nodes[parent].kind, isFirst = tree.children(of: parent).first == child
			switch kind {
			case .assignment: return isFirst ? .written : .read
			case .postfix: return .written
			case .unary:
				let text = tree.text(of: parent)
				return text.hasPrefix("++") || text.hasPrefix("--") ? .written : text.hasPrefix("&") ? .reference : .read
			case .unset, .catchClause: return .written
			case .global, .staticVariables: return .reference
			case .foreachStatement:
				// `foreach ($x as &$item)` changes the items of it.
				if isFirst, child == place || Self.chain.contains(tree.nodes[child].kind), tree.children(of: parent).dropFirst().contains(where: {
					tree.nodes[$0].kind != .block && (tree.text(of: $0).hasPrefix("&") || tokenBefore($0).map { tree.text(of: $0) } == "&")
				}) { return .reference }
				return isFirst || tree.nodes[child].kind == .block ? .read : .written
			case .arrayAccess, .propertyFetch:
				guard isFirst else { return .read }
			case .listExpression, .arrayLiteral, .arrayElement: break
			default: return .read
			}
			child = parent
			parent = walk.parents[child]
		}
		return .read
	}

	/// `&$x` in `= &$x`, `as &$x`, `[&$x]` and parameters.
	private func isReference(_ place: Int) -> Bool {
		let parent = walk.parents[place]
		if tree.nodes[parent].kind == .parameter { return tree.nodes[parent].modifiers.contains(.byReference) }
		// `&$x[0]` binds an item of it.
		return tokenBefore(place).map { tree.text(of: $0) } == "&" && !isOperand(place)
	}

	/// Whether the `&` before the node is the binary operator.
	private func isOperand(_ place: Int) -> Bool {
		var child = place
		while Self.chain.contains(tree.nodes[walk.parents[child]].kind), tree.children(of: walk.parents[child]).first == child {
			child = walk.parents[child]
		}
		let parent = walk.parents[child]
		return tree.nodes[parent].kind == .binary && tree.children(of: parent).first != child
	}

	// MARK: Where the value may go

	/// Refuses places where only a variable can stand.
	private mutating func checkPlace(_ place: Int, value: Int) throws {
		var child = place
		let direct = walk.parents[place], kind = tree.nodes[direct].kind
		let isFirst = tree.children(of: direct).first == place
		if [.closureUse, .newExpression].contains(kind) { throw Refusal.reference }
		if [.propertyFetch, .methodCall, .staticCall, .staticPropertyFetch, .classConstFetch].contains(kind), !isFirst { throw Refusal.reference }
		if kind == .binary, tokenBefore(place).map({ tree.text(of: $0).lowercased() }) == "instanceof" { throw Refusal.reference }
		if try takesReference(place) { throw Refusal.reference }
		while child != owner {
			child = walk.parents[child]
			switch tree.nodes[child].kind {
			case .interpolatedString: throw Refusal.reference
			// A parameter of the function could have the name of a variable in the value.
			case .arrowFunction where child != owner && !variables(in: value).isEmpty: throw Refusal.reference
			default: break
			}
		}
	}

	/// Whether the variable is an argument of a function known to take it by reference.
	mutating func takesReference(_ place: Int) throws -> Bool {
		var item = place, list = walk.parents[place]
		if tree.nodes[list].kind == .argument { item = list; list = walk.parents[list] }
		guard tree.nodes[list].kind == .argumentList, let position = tree.children(of: list).firstIndex(of: item) else { return false }
		let call = walk.parents[list]
		let name: Int? = switch tree.nodes[call].kind {
		case .call: tree.children(of: call).first
		case .methodCall, .staticCall: tree.children(of: call).dropFirst().first
		default: nil
		}
		guard let name, tree.nodes[name].kind == .name else { return false }
		var callee = tree.text(of: name).lowercased()
		if callee.hasPrefix("\\") { callee.removeFirst() }
		if tree.nodes[call].kind == .call, let from = Self.changing[callee] { return position >= from }
		let token = Int(tree.nodes[name].endToken) - 1
		finder.readScope(before: token)
		finder.budget = 500
		for found in finder.resolve(token: token) {
			guard let source = found.path == finder.path ? tree.source : read(found.path) else { continue }
			let other = found.path == finder.path ? tree : PHPParser.parse(source)
			let start = found.symbol.nameRange.lowerBound
			for node in other.nodes.indices where [.function, .method].contains(other.nodes[node].kind) {
				guard let name = other.child(node, .name), other.tokens[Int(other.nodes[name].firstToken)].start == start,
				      let list = other.child(node, .parameterList) else { continue }
				let parameters = other.children(of: list, .parameter).map { other.nodes[$0].modifiers }
				if tree.nodes[item].kind == .argument, parameters.contains(where: { $0.contains(.byReference) }) { return true }
				if position < parameters.count { return parameters[position].contains(.byReference) }
				return parameters.last.map { $0.contains(.variadic) && $0.contains(.byReference) } ?? false
			}
		}
		return false
	}

	/// Built-in functions that change their arguments, from which one on.
	private static let changing: [String: Int] = {
		var result: [String: Int] = ["preg_match": 2, "preg_match_all": 2, "exec": 1, "sscanf": 2, "similar_text": 2, "openssl_sign": 1]
		for name in ["sort", "rsort", "usort", "uasort", "uksort", "ksort", "krsort", "asort", "arsort", "natsort", "natcasesort",
		             "shuffle", "array_multisort", "array_push", "array_pop", "array_shift", "array_unshift", "array_splice",
		             "array_walk", "array_walk_recursive", "reset", "end", "next", "prev", "current", "key", "settype"] {
			result[name] = 0
		}
		return result
	}()

	// MARK: Values

	/// Whether the value is the same at all the uses, however often it is read.
	private func isStable(_ value: Int, after end: Int, uses: [Int]) throws -> Bool {
		var stack = [value]
		while let index = stack.popLast() {
			switch tree.nodes[index].kind {
			case .literal, .name, .parenthesized, .ternary, .arrayLiteral, .arrayElement, .classConstFetch, .interpolatedString: break
			case .variable: if isReference(index) { throw Refusal.reference }
			case .binary:
				let parts = tree.children(of: index)
				let op = parts.first.flatMap(tokenAfter).map { tree.text(of: $0) } ?? ""
				// They may throw.
				if ["/", "%", "**"].contains(op) { return false }
			case .unary:
				guard let sign = tree.text(of: index).first, "!-+~".contains(sign), !tree.text(of: index).hasPrefix("--"),
				      !tree.text(of: index).hasPrefix("++") else { return false }
			default: return false
			}
			stack.append(contentsOf: tree.children(of: index))
		}
		// The last use may come after anything that follows the assignment.
		for name in variables(in: value) where name != "$this" {
			for place in occurrences(of: name) {
				switch use(of: place) {
				case .reference: return false
				case .written: if walk.span(place).lowerBound > end { return false }
				case .read:
					// A function may take it by reference.
					let list = tree.nodes[walk.parents[place]].kind
					if walk.span(place).lowerBound > end, list == .argumentList || list == .argument { return false }
				}
			}
		}
		return true
	}

	/// Any other value may go to one place of the next statement, when it always runs there, first.
	private func checkNext(_ uses: [Int], statement: Int, value: Int) throws {
		guard uses.count == 1, !walk.hasSideEffects(value), let holder = try? walk.statement(holding: uses[0]),
		      Int(tree.nodes[statement].nextSibling) == holder else { throw Refusal.order }
		let start = walk.span(uses[0]).lowerBound
		if tree.nodes[holder].kind == .echo, let first = tree.children(of: holder).first, !isInside(uses[0], first) { throw Refusal.order }
		let effects: Set<PHPNodeKind> = [
			.call, .methodCall, .staticCall, .newExpression, .cloneExpression, .assignment, .postfix, .unary, .yieldExpression,
			.throwExpression, .matchExpression,
		]
		for index in tree.nodes.indices where effects.contains(tree.nodes[index].kind) && isInside(index, holder) {
			let span = walk.span(index)
			if span.upperBound <= start, !span.isEmpty { throw Refusal.order }
		}
		// PHP reads a plain variable late, so `$x + ($a = 1)` would see the new `$a`.
		for name in variables(in: value) {
			for place in occurrences(of: name) where isInside(place, holder) && use(of: place) != .read {
				let target = walk.parents[place]
				guard tree.nodes[target].kind == .assignment, isInside(uses[0], target) else { throw Refusal.order }
			}
		}
	}

	private func variables(in index: Int) -> Set<String> {
		let node = tree.nodes[index]
		return Set(tree.tokens[Int(node.firstToken)..<Int(node.endToken)].filter { $0.kind == .variable }.map { tree.text(of: $0) })
	}

	private func occurrences(of variable: String) -> [Int] {
		tree.nodes.indices.filter { tree.nodes[$0].kind == .variable && tree.text(of: $0) == variable && isInside($0, owner) }
	}

	private func needsParentheses(_ value: Int, at place: Int) -> Bool {
		let parent = walk.parents[place]
		return Self.needsParentheses(tree.nodes[value].kind, in: tree.nodes[parent].kind, isFirst: tree.children(of: parent).first == place)
	}

	/// Whether a value needs them as a child of `parent`.
	static func needsParentheses(_ value: PHPNodeKind, in parent: PHPNodeKind, isFirst: Bool) -> Bool {
		let simple: Set<PHPNodeKind> = [
			.literal, .name, .variable, .interpolatedString, .parenthesized, .arrayLiteral, .call, .methodCall, .staticCall,
			.propertyFetch, .staticPropertyFetch, .classConstFetch, .arrayAccess,
		]
		if simple.contains(value) {
			// `FOO()` and `'foo'::bar()` would mean something else than the value of the constant or string.
			return isFirst && [.name, .literal, .interpolatedString, .propertyFetch, .staticPropertyFetch, .classConstFetch].contains(value)
				&& [.call, .methodCall, .staticCall, .propertyFetch, .staticPropertyFetch, .classConstFetch].contains(parent)
				&& !(value == .propertyFetch && [.methodCall, .propertyFetch].contains(parent))
		}
		switch parent {
		case .parenthesized, .argument, .argumentList, .echo, .returnStatement, .arrayElement, .arrayLiteral, .expressionStatement, .ifStatement,
		     .switchStatement, .foreachStatement: return false
		case .assignment, .arrayAccess: return isFirst
		default: return true
		}
	}

	// MARK: Tree

	private func text(_ range: Range<Int>) -> String { String(decoding: tree.source[range], as: UTF8.self) }

	/// The statement with a doc comment about the variable right before it.
	private func withComment(_ span: Range<Int>, _ variable: String) -> Range<Int> {
		guard let first = tree.tokens.firstIndex(where: { Int($0.start) == span.lowerBound }) else { return span }
		var at = first - 1
		while at >= 0, tree.tokens[at].kind == .whitespace { at -= 1 }
		guard at >= 0, tree.tokens[at].kind == .docComment, tree.text(of: tree.tokens[at]).contains(variable) else { return span }
		return Int(tree.tokens[at].start)..<span.upperBound
	}

	func isInside(_ index: Int, _ ancestor: Int) -> Bool {
		var at = index
		while at >= 0 {
			if at == ancestor { return true }
			at = walk.parents[at]
		}
		return false
	}

	func tokenAfter(_ index: Int) -> PHPToken? {
		var at = Int(tree.nodes[index].endToken)
		while tree.tokens.indices.contains(at), tree.tokens[at].isTrivia { at += 1 }
		return tree.tokens.indices.contains(at) ? tree.tokens[at] : nil
	}

	func tokenBefore(_ index: Int) -> PHPToken? {
		var at = Int(tree.nodes[index].firstToken) - 1
		while at >= 0, tree.tokens[at].isTrivia { at -= 1 }
		return at >= 0 ? tree.tokens[at] : nil
	}
}
