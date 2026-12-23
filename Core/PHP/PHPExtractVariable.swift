/// Moves the selected expression into a new variable assigned just before the statement that
/// holds it. Only places where hoisting cannot change what the program does are accepted:
/// anything evaluated conditionally, repeatedly or by reference is refused.
nonisolated public struct PHPExtractVariable: Sendable {
	public enum Refusal: Error, Equatable {
		/// The selection is not exactly one expression.
		case noExpression
		/// A constant context, a declaration or something that must stay in place.
		case notExtractable
		/// May not run at all (`&&`, `??`, `?:`, `match`, `?->`, `elseif`, `case`).
		case conditional
		/// Runs on every pass of a loop.
		case loop
		/// The statement is not in a block, so nothing can be put before it.
		case noBlock
		/// Written to, so it must stay where it is.
		case assignmentTarget
		/// Part of an interpolated string.
		case inString
		/// Assigns, increments, yields or throws.
		case sideEffects
		case invalidName
		case taken
	}

	/// Bytes replaced by the variable.
	public let expression: Range<Int>
	public let suggestedName: String

	private let statementStart: Int
	private let separator: String
	private let text: String
	private let used: Set<String>

	public static func prepare(source: [UInt8], selection: Range<Int>) throws -> PHPExtractVariable {
		let range = trimmed(selection, in: source)
		guard !range.isEmpty else { throw Refusal.noExpression }
		let tree = PHPParser.parse(source)
		let walk = Walk(tree)
		guard let target = walk.expression(at: range) else { throw Refusal.noExpression }
		// `&$a` is no value but a link to the variable.
		if source[range.lowerBound] == UInt8(ascii: "&") { throw Refusal.notExtractable }
		let statement = try walk.statement(holding: target)
		// A broken statement may have been read differently than written.
		let around = walk.span(statement)
		if tree.diagnostics.contains(where: { Int($0.start) <= around.upperBound && Int($0.end) >= around.lowerBound }) {
			throw Refusal.notExtractable
		}
		if walk.hasSideEffects(target) { throw Refusal.sideEffects }
		let start = walk.span(statement).lowerBound
		// `<?= $a ?>` has no place for a statement.
		if let open = tree.tokens[..<Int(tree.nodes[statement].firstToken)].last(where: { $0.kind == .openTag || $0.kind == .closeTag }),
		   open.kind == .openTag, tree.text(of: open).hasPrefix("<?=") {
			throw Refusal.notExtractable
		}
		var lineStart = start
		while lineStart > 0, source[lineStart - 1] != 10 { lineStart -= 1 }
		let indent = Array(source[lineStart..<start])
		let newline = source.contains(13) ? "\r\n" : "\n"
		let separator = indent.allSatisfy { $0 == 32 || $0 == 9 }
			? newline + String(decoding: indent, as: UTF8.self) : " "
		let used = walk.variables(in: walk.scope(of: target))
		return PHPExtractVariable(
			expression: range, suggestedName: walk.suggestion(for: target, avoiding: used),
			statementStart: start, separator: separator, text: String(decoding: source[range], as: UTF8.self), used: used)
	}

	/// The edits in file order. `name` may start with `$`.
	public func edits(name: String) throws -> [(Range<Int>, String)] {
		let bare = name.hasPrefix("$") ? String(name.dropFirst()) : name
		guard Self.isValid(bare), bare != "this" else { throw Refusal.invalidName }
		guard !used.contains(bare) else { throw Refusal.taken }
		return edits(assigningTo: "$" + bare, with: "=")
	}

	/// The edits with the value kept in `place`, a variable or a property.
	func edits(assigningTo place: String, with op: String) -> [(Range<Int>, String)] {
		let assignment = "\(place) \(op) \(text);\(separator)"
		if statementStart == expression.lowerBound {
			return [(expression, assignment + place)]
		}
		return [(statementStart..<statementStart, assignment), (expression, place)]
	}

	/// The selection without the spaces around it, empty when it is not in the text.
	static func trimmed(_ selection: Range<Int>, in source: [UInt8]) -> Range<Int> {
		var from = selection.lowerBound, to = selection.upperBound
		guard from >= 0, to <= source.count else { return 0..<0 }
		while from < to, isSpace(source[from]) { from += 1 }
		while to > from, isSpace(source[to - 1]) { to -= 1 }
		return from..<to
	}

	static func isValid(_ name: String) -> Bool {
		guard let first = name.unicodeScalars.first else { return false }
		func head(_ c: Unicode.Scalar) -> Bool { c == "_" || c.properties.isAlphabetic && c.isASCII || c.value >= 0x80 }
		return head(first) && name.unicodeScalars.allSatisfy { head($0) || ("0"..."9").contains($0) }
	}

	private static func isSpace(_ byte: UInt8) -> Bool { byte == 32 || byte == 9 || byte == 10 || byte == 13 }

	// MARK: Tree

	struct Walk {
		let tree: PHPSyntaxTree
		let parents: [Int]

		init(_ tree: PHPSyntaxTree) {
			self.tree = tree
			var parents = [Int](repeating: -1, count: tree.nodes.count)
			for index in tree.nodes.indices {
				var child = Int(tree.nodes[index].firstChild)
				while tree.nodes.indices.contains(child) {
					parents[child] = index
					child = Int(tree.nodes[child].nextSibling)
				}
			}
			self.parents = parents
		}

		/// Byte range without leading or trailing whitespace and comments.
		func span(_ index: Int) -> Range<Int> {
			let node = tree.nodes[index]
			var first = Int(node.firstToken), last = Int(node.endToken)
			while first < last, tree.tokens[first].isTrivia { first += 1 }
			while last > first, tree.tokens[last - 1].isTrivia { last -= 1 }
			guard first < last else { return 0..<0 }
			return Int(tree.tokens[first].start)..<Int(tree.tokens[last - 1].end)
		}

		static let extractable: Set<PHPNodeKind> = [
			.literal, .interpolatedString, .parenthesized, .arrayLiteral, .binary, .unary, .cast, .ternary,
			.call, .methodCall, .staticCall, .propertyFetch, .staticPropertyFetch, .classConstFetch, .arrayAccess,
			.newExpression, .cloneExpression, .closure, .arrowFunction, .matchExpression,
		]

		/// The outermost expression covering exactly the range.
		func expression(at range: Range<Int>) -> Int? {
			tree.nodes.indices
				.filter { Self.extractable.contains(tree.nodes[$0].kind) && span($0) == range }
				.min { depth($0) < depth($1) }
		}

		func depth(_ index: Int) -> Int {
			var n = 0, at = index
			while parents[at] >= 0 { n += 1; at = parents[at] }
			return n
		}

		private func children(_ index: Int) -> [Int] { tree.children(of: index) }

		private func firstChild(_ index: Int) -> Int? {
			let child = Int(tree.nodes[index].firstChild)
			return tree.nodes.indices.contains(child) ? child : nil
		}

		private static let statements: Set<PHPNodeKind> = [
			.block, .expressionStatement, .emptyStatement, .echo, .returnStatement, .ifStatement, .elseClause,
			.whileStatement, .doWhile, .forStatement, .foreachStatement, .switchStatement, .breakStatement,
			.continueStatement, .tryStatement, .global, .staticVariables, .unset, .goto, .label, .declare,
			.haltCompiler, .function, .classDeclaration, .interfaceDeclaration, .traitDeclaration, .enumDeclaration,
			.inlineHTML, .namespace, .useDeclaration, .constDeclaration,
		]
		private static let containers: Set<PHPNodeKind> = [.file, .block, .caseClause, .defaultClause, .namespace]
		/// Statements that evaluate their expression once, first.
		private static let insertable: Set<PHPNodeKind> = [
			.expressionStatement, .echo, .returnStatement, .ifStatement, .foreachStatement, .switchStatement,
		]
		private static let fixed: Set<PHPNodeKind> = [
			.parameter, .propertyElement, .classConst, .constElement, .attribute, .attributeGroup, .enumCase,
			.staticVariables, .global, .declare, .unset, .useClause, .traitAdaptation, .constDeclaration,
			.extendsClause, .implementsClause, .classBody, .arrowFunction, .anonymousClass, .haltCompiler,
		]
		/// Functions that read variables by name or take them by reference.
		private static let special: Set<String> = [
			"isset", "empty", "compact", "extract", "func_get_args", "get_defined_vars", "unset",
		]
		private static let chain: Set<PHPNodeKind> = [.propertyFetch, .methodCall, .call, .arrayAccess, .classConstFetch, .staticCall]

		/// The statement the variable is assigned before. Throws when hoisting would change behaviour.
		func statement(holding target: Int) throws -> Int {
			var child = target
			while true {
				let parent = parents[child]
				guard parent >= 0 else { throw Refusal.notExtractable }
				let kind = tree.nodes[parent].kind, childKind = tree.nodes[child].kind
				if Self.containers.contains(kind), Self.statements.contains(childKind) {
					guard Self.insertable.contains(childKind) else { throw Refusal.notExtractable }
					// Nothing is left of `foo();` when all of it moves.
					if childKind == .expressionStatement, firstChild(child) == target { throw Refusal.notExtractable }
					return child
				}
				// A statement of `if (…) echo …;` or the alternative syntax has no braces to put a line in.
				if Self.statements.contains(childKind) { throw Refusal.noBlock }
				try check(parent: parent, kind: kind, child: child, childKind: childKind)
				child = parent
			}
		}

		private func check(parent: Int, kind: PHPNodeKind, child: Int, childKind: PHPNodeKind) throws {
			if Self.fixed.contains(kind) { throw Refusal.notExtractable }
			let isStatement = Self.statements.contains(childKind)
			let isFirst = firstChild(parent) == child
			switch kind {
			case .interpolatedString: throw Refusal.inString
			case .assignment where isFirst: throw Refusal.assignmentTarget
			case .whileStatement, .doWhile, .forStatement: if !isStatement { throw Refusal.loop }
			case .elseIfClause, .caseClause, .matchArm: if !isStatement { throw Refusal.conditional }
			case .ternary where !isFirst: throw Refusal.conditional
			case .unary where tree.text(of: parent).hasPrefix("@"): throw Refusal.notExtractable
			case .binary:
				// Which operators sit next to the operand.
				let range = span(child)
				let before = previousWord(before: range.lowerBound), after = nextWord(after: range.upperBound)
				if after == "??" || before == "??" || (!isFirst && ["&&", "||", "and", "or"].contains(before)) {
					throw Refusal.conditional
				}
			case .argumentList:
				let call = parents[parent]
				if call >= 0, tree.nodes[call].kind == .call, let callee = firstChild(call), tree.nodes[callee].kind == .name,
				   Self.special.contains(tree.text(of: callee).lowercased()) {
					throw Refusal.notExtractable
				}
			default: break
			}
			if Self.chain.contains(kind), !isFirst, let receiver = firstChild(parent), hasNullsafe(receiver) {
				throw Refusal.conditional
			}
			if kind == .propertyFetch || kind == .methodCall, !isFirst, isNullsafe(parent) { throw Refusal.conditional }
		}

		/// A `?->` anywhere along the access chain: the rest of it may be skipped.
		private func hasNullsafe(_ index: Int) -> Bool {
			var at = index
			while Self.chain.contains(tree.nodes[at].kind) {
				if isNullsafe(at) { return true }
				guard let next = firstChild(at) else { return false }
				at = next
			}
			return false
		}

		private func isNullsafe(_ index: Int) -> Bool {
			guard tree.nodes[index].kind == .propertyFetch || tree.nodes[index].kind == .methodCall,
			      let receiver = firstChild(index) else { return false }
			var at = Int(tree.nodes[receiver].endToken)
			while tree.tokens.indices.contains(at), tree.tokens[at].isTrivia { at += 1 }
			return tree.tokens.indices.contains(at) && tree.tokens[at].op == PHPOp.nullsafe
		}

		private func previousWord(before offset: Int) -> String {
			guard let token = tree.tokens.last(where: { $0.end <= offset && !$0.isTrivia }) else { return "" }
			return tree.text(of: token).lowercased()
		}

		private func nextWord(after offset: Int) -> String {
			guard let token = tree.tokens.first(where: { $0.start >= offset && !$0.isTrivia }) else { return "" }
			return tree.text(of: token).lowercased()
		}

		/// Assignments, increments, `yield`, `throw` and `print`/`include` inside, not counting nested functions.
		func hasSideEffects(_ target: Int) -> Bool {
			var stack = [target]
			while let index = stack.popLast() {
				let node = tree.nodes[index]
				switch node.kind {
				case .closure, .arrowFunction, .anonymousClass: continue
				case .assignment, .postfix, .yieldExpression, .throwExpression: return true
				case .unary:
					let word = firstWord(of: index)
					if ["++", "--", "print", "include", "include_once", "require", "require_once"].contains(word) { return true }
				default: break
				}
				stack.append(contentsOf: children(index))
			}
			return false
		}

		private func firstWord(of index: Int) -> String {
			var at = Int(tree.nodes[index].firstToken)
			while tree.tokens.indices.contains(at), tree.tokens[at].isTrivia { at += 1 }
			return tree.tokens.indices.contains(at) ? tree.text(of: tree.tokens[at]).lowercased() : ""
		}

		// MARK: Names

		/// The function-like node whose variables the new one must not clash with, else the file.
		func scope(of index: Int) -> Int {
			var at = parents[index]
			while at >= 0 {
				if [.function, .method, .closure].contains(tree.nodes[at].kind) { return at }
				at = parents[at]
			}
			return 0
		}

		/// Variable names used anywhere in the node, without `$`.
		func variables(in index: Int) -> Set<String> {
			let node = tree.nodes[index]
			var names = Set<String>()
			for token in tree.tokens[Int(node.firstToken)..<Int(node.endToken)] where token.kind == .variable {
				names.insert(String(tree.text(of: token).dropFirst()))
			}
			return names
		}

		func suggestion(for index: Int, avoiding used: Set<String>) -> String {
			let base = baseName(of: index)
			guard used.contains(base) else { return base }
			var n = 2
			while used.contains("\(base)\(n)") { n += 1 }
			return "\(base)\(n)"
		}

		private func baseName(of index: Int) -> String {
			switch tree.nodes[index].kind {
			case .methodCall, .staticCall, .call:
				return Self.fromMember(lastName(of: index), dropping: ["get", "is", "has", "find", "load", "create"]) ?? "result"
			case .propertyFetch, .staticPropertyFetch, .classConstFetch:
				return Self.fromMember(lastName(of: index), dropping: []) ?? "value"
			case .newExpression:
				return Self.fromMember(lastName(of: index), dropping: []) ?? "object"
			case .arrayLiteral: return "items"
			case .interpolatedString: return "text"
			case .literal:
				let text = tree.text(of: index)
				return text.first.map { $0.isNumber } == true ? "number" : "text"
			case .binary, .unary, .ternary, .cast: return "result"
			case .closure, .arrowFunction: return "callback"
			default: return "value"
			}
		}

		/// The last identifier of a call, access or `new`.
		private func lastName(of index: Int) -> String {
			var found = ""
			let node = tree.nodes[index]
			var at = Int(node.firstToken)
			let end = Int(node.endToken)
			// Stop at the argument list so `a(b())` names `a`.
			var depth = 0
			while at < end {
				let token = tree.tokens[at]
				if token.kind == .op {
					let c = tree.source[Int(token.start)]
					if c == UInt8(ascii: "(") || c == UInt8(ascii: "[") { depth += 1 } else if c == UInt8(ascii: ")") || c == UInt8(ascii: "]") { depth -= 1 }
				} else if depth == 0, token.kind == .ident || token.kind == .name || token.kind == .variable {
					found = tree.text(of: token)
				}
				at += 1
			}
			return found
		}

		private static func fromMember(_ name: String, dropping prefixes: [String]) -> String? {
			var word = name.hasPrefix("$") ? String(name.dropFirst()) : name
			if let slash = word.lastIndex(of: "\\") { word = String(word[word.index(after: slash)...]) }
			for prefix in prefixes where word.hasPrefix(prefix) && word.count > prefix.count {
				let rest = word.dropFirst(prefix.count)
				if rest.first?.isUppercase == true { word = String(rest); break }
			}
			guard PHPExtractVariable.isValid(word), word != "this" else { return nil }
			return word.prefix(1).lowercased() + word.dropFirst()
		}
	}
}
