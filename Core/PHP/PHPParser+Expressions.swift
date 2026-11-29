/// Precedence climbing over the PHP operator table. Left associative operators of one level share
/// a flat `.binary` node, so long chains do not nest; access chains do nest, built iteratively.
nonisolated extension PHPParser {
	/// Binding powers, higher binds tighter.
	private enum Level {
		static let logicalOr = 1, logicalXor = 2, logicalAnd = 3
		/// Operand of `print`, `yield`, `include`, `throw` and arrow function bodies.
		static let keywordOperand = 4
		static let assignment = 5, ternary = 6, coalesce = 7, booleanOr = 8, booleanAnd = 9
		static let bitOr = 10, bitXor = 11, bitAnd = 12, equality = 13, comparison = 14, pipe = 15
		static let concat = 16, shift = 17, additive = 18, multiplicative = 19, not = 20, instanceOf = 21
		static let unary = 22, power = 23
	}

	private static let binaryLevels: [String: Int] = [
		"or": Level.logicalOr, "xor": Level.logicalXor, "and": Level.logicalAnd, "??": Level.coalesce,
		"||": Level.booleanOr, "&&": Level.booleanAnd, "|": Level.bitOr, "^": Level.bitXor, "&": Level.bitAnd,
		"==": Level.equality, "!=": Level.equality, "===": Level.equality, "!==": Level.equality, "<>": Level.equality, "<=>": Level.equality,
		"<": Level.comparison, ">": Level.comparison, "<=": Level.comparison, ">=": Level.comparison, "|>": Level.pipe,
		".": Level.concat, "<<": Level.shift, ">>": Level.shift, "+": Level.additive, "-": Level.additive,
		"*": Level.multiplicative, "/": Level.multiplicative, "%": Level.multiplicative, "instanceof": Level.instanceOf, "**": Level.power,
	]

	private static let assignmentOperators: Set<String> = [
		"=", "+=", "-=", "*=", "/=", ".=", "%=", "**=", "&=", "|=", "^=", "<<=", ">>=", "??=",
	]

	private static let castTypes: Set<String> = [
		"int", "integer", "bool", "boolean", "float", "double", "real", "string", "binary", "array", "object", "unset", "void",
	]

	/// Lowercased text of a short token, used to look operators and contextual words up.
	private func word(_ n: Int = 0) -> String {
		let t = token(n)
		guard t.kind == .op || t.kind == .ident, t.end - t.start <= 15 else { return "" }
		return String(decoding: source[Int(t.start)..<Int(t.end)], as: UTF8.self).lowercased()
	}

	var startsExpression: Bool {
		switch kind() {
		case .variable, .name, .number, .string, .heredoc, .stringStart, .attrOpen: true
		case .op: ["(", "[", "!", "-", "+", "~", "@", "&", "$", "++", "--"].contains(word())
		case .ident:
			if let keyword = keyword() {
				!keyword.onlyStartsStatement && ![.as, .and, .or, .xor, .instanceof, .insteadof, .extends, .implements].contains(keyword)
			} else {
				true
			}
		default: false
		}
	}

	/// One expression whose operators bind at least as tight as `minimum`.
	mutating func expression(_ minimum: Int = 0) {
		guard startsExpression else { return report(.expected("expression")) }
		guard depth < Self.maxDepth else { return skipTooDeepExpression() }
		depth += 1
		defer { depth -= 1 }
		operand()
		operators(minimum)
	}

	mutating func expressionList() {
		repeat { expression() } while eat(",")
	}

	/// `( expression )` of a control structure.
	mutating func condition() {
		expect("(")
		expression()
		close(")")
	}

	// MARK: Operators

	private mutating func operators(_ minimum: Int) {
		while true {
			let text = word()
			if Self.assignmentOperators.contains(text) {
				// `!$a = f()` assigns first: a target takes the assignment whatever binds tighter on its left.
				let assignable = isLastChildAssignable
				guard assignable || minimum <= Level.assignment else { return }
				wrapLast(.assignment) { p in
					if !assignable { p.report(.unexpected) }
					p.advance()
					p.expression(Level.assignment)
				}
			} else if text == "?" {
				guard minimum <= Level.ternary else { return }
				wrapLast(.ternary) { p in
					p.advance()
					if !p.eat(":") {
						p.expression()
						p.expect(":")
					}
					p.expression(Level.ternary + 1)
				}
			} else {
				guard let level = Self.binaryLevels[text], level >= minimum else { return }
				wrapLast(.binary) { p in
					repeat {
						p.advance()
						switch level {
						case Level.instanceOf: p.classReference()
						case Level.power: p.expression(level)
						default: p.expression(level + 1)
						}
					} while Self.binaryLevels[p.word()] == level
				}
			}
		}
	}

	private var lastChildKind: PHPNodeKind? {
		guard let child = open.last?.lastChild, child >= 0 else { return nil }
		return nodes[child].kind
	}

	private var isLastChildAssignable: Bool {
		switch lastChildKind {
		case .variable, .dynamicVariable, .arrayAccess, .propertyFetch, .staticPropertyFetch, .arrayLiteral, .listExpression: true
		default: false
		}
	}

	// MARK: Operands

	/// Adds exactly one node; the caller has checked `startsExpression`.
	private mutating func operand() {
		switch kind() {
		case .variable: variable()
		case .name: name()
		case .number, .string, .heredoc: node(.literal) { $0.advance() }
		case .stringStart: interpolatedString()
		case .attrOpen: return closure()
		case .op:
			switch word() {
			case "(":
				if Self.castTypes.contains(word(1)), isOp(")", 2) {
					return node(.cast) { p in
						p.advance()
						p.advance()
						p.advance()
						p.expression(Level.unary)
					}
				}
				parenthesized()
			case "[": arrayLiteral(.arrayLiteral, closer: "]")
			case "$": dynamicVariable()
			case "!": return prefix(.unary, Level.not)
			default: return prefix(.unary, Level.unary)
			}
		default:
			return wordOperand()
		}
		accessChain()
	}

	private mutating func wordOperand() {
		switch keyword() {
		case .new: newExpression()
		case .fn, .function: return closure()
		case .static where keyword(1) == .fn || keyword(1) == .function: return closure()
		case .clone: return cloneExpression()
		case .yield: return yieldExpression()
		case .throw: return prefix(.throwExpression, Level.keywordOperand)
		case .print, .include, .includeOnce, .require, .requireOnce: return prefix(.unary, Level.keywordOperand)
		case .array where isOp("(", 1): arrayLiteral(.arrayLiteral, closer: ")")
		case .list where isOp("(", 1): arrayLiteral(.listExpression, closer: ")")
		case .match where isMatch: matchExpression()
		default: name()
		}
		accessChain()
	}

	private mutating func prefix(_ kind: PHPNodeKind, _ level: Int) {
		node(kind) { p in
			p.advance()
			p.expression(level)
		}
	}

	private mutating func parenthesized() {
		node(.parenthesized) { p in
			p.advance()
			p.expression()
			p.close(")")
		}
	}

	/// `$$name` and `${expression}`.
	private mutating func dynamicVariable() {
		guard depth < Self.maxDepth else { return skipTooDeepExpression() }
		depth += 1
		defer { depth -= 1 }
		node(.dynamicVariable) { p in
			p.advance()
			if p.eat("{") {
				p.expression()
				p.close("}")
			} else if p.isOp("$") {
				p.dynamicVariable()
			} else {
				p.variable()
			}
		}
	}

	/// Calls, offsets and member access after an operand. Without `calls` it stops at anything
	/// that cannot be part of the class name after `new` or `instanceof`.
	private mutating func accessChain(calls: Bool = true) {
		while true {
			if calls, isOp("(") {
				wrapLast(.call) { $0.argumentList() }
			} else if isOp("[") || isOp("{") && isCurlyOffset {
				wrapLast(.arrayAccess) { p in
					let closer: Character = p.isOp("[") ? "]" : "}"
					p.advance()
					if !p.isOp(closer) { p.expression() }
					p.close(closer)
				}
			} else if isOp(PHPOp.arrow) || isOp(PHPOp.nullsafe) {
				wrapLast(.propertyFetch) { p in
					p.advance()
					p.memberName()
					if calls, p.isOp("(") {
						p.setKind(.methodCall)
						p.argumentList()
					}
				}
			} else if isOp(PHPOp.doubleColon), calls || kind(1) == .variable || isOp("$", 1) {
				wrapLast(.classConstFetch) { p in
					p.advance()
					let isVariable = p.kind() == .variable || p.isOp("$")
					p.memberName()
					if calls, p.isOp("(") {
						p.setKind(.staticCall)
						p.argumentList()
					} else if isVariable {
						p.setKind(.staticPropertyFetch)
					}
				}
			} else if calls, isOperator("++") || isOperator("--") {
				wrapLast(.postfix) { $0.advance() }
			} else {
				return
			}
		}
	}

	/// The PHP 7 offset syntax `$a{0}`.
	private var isCurlyOffset: Bool {
		switch lastChildKind {
		case .variable, .dynamicVariable, .arrayAccess, .propertyFetch, .staticPropertyFetch: !atHookList()
		default: false
		}
	}

	private mutating func memberName() {
		if kind() == .variable {
			variable()
		} else if isOp("$") {
			dynamicVariable()
		} else if eat("{") {
			expression()
			close("}")
		} else {
			name()
		}
	}

	// MARK: Strings

	/// Children are the interpolated expressions; the text between them stays in the tokens.
	private mutating func interpolatedString() {
		node(.interpolatedString) { p in
			p.advance()
			while true {
				if p.kind() == .stringPart {
					p.advance()
				} else if p.kind() == .variable {
					p.simpleInterpolation()
				} else if p.eat("{") {
					p.expression()
					p.close("}")
				} else if p.isOp("$"), p.isOp("{", 1) {
					p.dollarBraceInterpolation()
				} else {
					break
				}
			}
			if p.kind() == .stringEnd { p.advance() } else { p.report(.expected("end of string")) }
		}
	}

	/// `$a`, `$a[key]` or `$a->b` directly in the text.
	private mutating func simpleInterpolation() {
		variable()
		if isOp("[") {
			wrapLast(.arrayAccess) { p in
				p.advance()
				if p.kind() == .variable {
					p.variable()
				} else if p.kind() == .number || p.kind() == .ident {
					// A bare word is a string key here, not a constant.
					p.node(.literal) { $0.advance() }
				} else if p.isOp("-"), p.kind(1) == .number {
					p.node(.literal) { p in
						p.advance()
						p.advance()
					}
				} else {
					p.report(.expected("offset"))
				}
				p.expect("]")
			}
		} else if isOp(PHPOp.arrow) || isOp(PHPOp.nullsafe) {
			wrapLast(.propertyFetch) { p in
				p.advance()
				p.name()
			}
		}
	}

	/// `${name}` and `${name[0]}` name the variable directly, anything else is an expression.
	private mutating func dollarBraceInterpolation() {
		let isName = kind(2) == .ident && (isOp("}", 3) || isOp("[", 3))
		if isName, isOp("[", 3) {
			node(.arrayAccess) { p in
				p.node(.dynamicVariable) { p in
					p.advance()
					p.advance()
					p.node(.literal) { $0.advance() }
				}
				p.advance()
				p.expression()
				p.close("]")
				p.close("}")
			}
		} else {
			node(.dynamicVariable) { p in
				p.advance()
				p.advance()
				if isName {
					p.node(.literal) { $0.advance() }
				} else {
					p.expression()
				}
				p.close("}")
			}
		}
	}

	// MARK: new, clone, yield

	private mutating func newExpression() {
		node(.newExpression) { p in
			p.advance()
			if p.kind() == .attrOpen || p.keyword() == .class || p.keyword() == .readonly || p.keyword() == .final {
				p.anonymousClass()
			} else {
				p.classReference()
				if p.isOp("(") { p.argumentList() }
			}
		}
	}

	/// A class name or an expression that yields one, without a call.
	private mutating func classReference() {
		if kind() == .ident || kind() == .name {
			name()
		} else if kind() == .variable {
			variable()
		} else if isOp("$") {
			dynamicVariable()
		} else if isOp("(") {
			return expression(Level.unary)
		} else {
			return report(.expected("class name"))
		}
		accessChain(calls: false)
	}

	/// PHP 8.5 `clone($object, [...])` takes arguments; otherwise `clone` is a prefix operator.
	private mutating func cloneExpression() {
		let takesArguments = isOp("(", 1) && (isOp(")", 2) || isOperator("...", 2) || kind(2) == .ident && isOp(":", 3) || hasCommaInParentheses(1))
		node(.cloneExpression) { p in
			p.advance()
			if takesArguments {
				p.argumentList()
			} else {
				p.expression(Level.unary)
			}
		}
		if takesArguments { accessChain() }
	}

	private mutating func yieldExpression() {
		node(.yieldExpression) { p in
			p.advance()
			if p.word() == "from" {
				p.advance()
				p.expression(Level.keywordOperand)
			} else if p.startsExpression {
				p.expression(Level.keywordOperand)
				if p.isOperator("=>") {
					p.advance()
					p.expression(Level.keywordOperand)
				}
			}
		}
	}

	// MARK: Closures

	/// `function` or `fn`, with optional attributes and `static`.
	private mutating func closure() {
		node(.closure) { p in
			p.attributes()
			p.modifiers()
			let isArrow = p.keyword() == .fn
			guard isArrow || p.keyword() == .function else { return p.report(.expected("function")) }
			p.advance()
			if isArrow { p.setKind(.arrowFunction) }
			if p.eat("&") { p.addModifiers(.byReference) }
			p.parameterList()
			if !isArrow, p.keyword() == .use { p.closureUse() }
			if p.eat(":") {
				p.node(.returnType) { $0.type() }
			}
			if isArrow {
				p.expectOperator("=>")
				p.expression(Level.keywordOperand)
			} else {
				p.block()
			}
		}
	}

	private mutating func closureUse() {
		node(.closureUse) { p in
			p.advance()
			p.expect("(")
			while !p.atEnd, !p.isOp(")") {
				let before = p.pos
				p.expression()
				if !p.eat(",") || p.pos == before { break }
			}
			p.close(")")
		}
	}

	// MARK: Arrays, arguments, match

	/// `[…]`, `array(…)` or `list(…)`; a skipped destructuring slot is an empty element.
	private mutating func arrayLiteral(_ kind: PHPNodeKind, closer: Character) {
		node(kind) { p in
			if p.keyword() != nil { p.advance() }
			p.advance()
			while !p.atEnd, !p.isOp(closer) {
				let before = p.pos
				p.node(.arrayElement) { p in
					if p.isOp(",") { return }
					if p.isOperator("...") {
						p.advance()
						p.addModifiers(.variadic)
					}
					p.expression()
					if p.isOperator("=>") {
						p.advance()
						p.expression()
					}
				}
				if !p.eat(",") || p.pos == before { break }
			}
			p.close(closer)
		}
	}

	/// Plain arguments are expressions; named and unpacked ones are wrapped in `.argument`.
	mutating func argumentList() {
		node(.argumentList) { p in
			p.expect("(")
			while !p.atEnd, !p.isOp(")") {
				let before = p.pos
				if p.kind() == .ident, p.isOp(":", 1) {
					p.node(.argument) { p in
						p.name()
						p.advance()
						p.expression()
					}
				} else if p.isOperator("...") {
					// `f(...)` creates a callable and has no expression.
					p.node(.argument) { p in
						p.advance()
						p.addModifiers(.variadic)
						if p.startsExpression { p.expression() }
					}
				} else {
					p.expression()
				}
				if !p.eat(",") || p.pos == before { break }
			}
			p.close(")")
		}
	}

	/// `match (…) {`; before PHP 8 `match` could name a function.
	private var isMatch: Bool {
		guard isOp("(", 1), let end = closingBracket(1) else { return false }
		return isOp("{", end + 1)
	}

	/// The last child of an arm is its result; a `default` arm has no other.
	private mutating func matchExpression() {
		node(.matchExpression) { p in
			p.advance()
			p.condition()
			p.expect("{")
			while !p.atEnd, !p.isOp("}") {
				let before = p.pos
				p.node(.matchArm) { p in
					if p.keyword() == .default {
						p.advance()
						p.eat(",")
					} else {
						repeat { p.expression() } while p.eat(",") && !p.isOperator("=>")
					}
					p.expectOperator("=>")
					p.expression()
				}
				if !p.eat(",") || p.pos == before { break }
			}
			p.close("}")
		}
	}

	// MARK: Lookahead and recovery

	/// Tokens a lookahead may read; keeps repeated scans over broken input linear enough.
	private static let lookaheadLimit = 4096

	/// Offset of the bracket that closes the one at offset `start`.
	func closingBracket(_ start: Int) -> Int? {
		var level = 0
		for n in start..<start + Self.lookaheadLimit {
			if kind(n) == .eof { return nil }
			if kind(n) == .attrOpen || isOp("(", n) || isOp("[", n) || isOp("{", n) {
				level += 1
			} else if isOp(")", n) || isOp("]", n) || isOp("}", n) {
				level -= 1
				if level == 0 { return n }
			}
		}
		return nil
	}

	private func hasCommaInParentheses(_ start: Int) -> Bool {
		var level = 0
		for n in start..<start + Self.lookaheadLimit {
			if kind(n) == .eof { return false }
			if kind(n) == .attrOpen || isOp("(", n) || isOp("[", n) || isOp("{", n) {
				level += 1
			} else if isOp(")", n) || isOp("]", n) || isOp("}", n) {
				level -= 1
				if level == 0 { return false }
			} else if level == 1, isOp(",", n) {
				return true
			}
		}
		return false
	}

	/// Expects a closing bracket; junk before it in the same statement is skipped.
	mutating func close(_ closer: Character) {
		if eat(closer) { return }
		report(.expected(String(closer)))
		var level = 0
		for n in 0..<Self.lookaheadLimit {
			if kind(n) == .eof || kind(n) == .closeTag || isOp(";", n) { return }
			if level == 0, isOp(closer, n) {
				for _ in 0...n { advance() }
				return
			}
			if isOp("(", n) || isOp("[", n) {
				level += 1
			} else if isOp(")", n) || isOp("]", n) {
				level -= 1
				if level < 0 { return }
			} else if isOp("{", n) || isOp("}", n) {
				return
			}
		}
	}

	/// Replaces a too deeply nested expression with one `.error` node.
	private mutating func skipTooDeepExpression() {
		report(.tooDeep)
		node(.error) { p in
			var level = 0
			while !p.atEnd, p.kind() != .closeTag {
				if p.kind() == .attrOpen || p.isOp("(") || p.isOp("[") || p.isOp("{") {
					level += 1
				} else if p.isOp(")") || p.isOp("]") || p.isOp("}") {
					if level == 0 { return }
					level -= 1
				} else if level == 0, p.isOp(";") || p.isOp(",") {
					return
				}
				p.advance()
			}
		}
	}
}
