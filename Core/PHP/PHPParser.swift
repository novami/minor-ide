/// Hand-written recursive descent parser. It accepts the union of PHP 7.2 to 8.5 syntax, never
/// fails and never traps: broken input produces diagnostics and `.error` nodes.
/// Nesting is limited, and every loop either consumes a token or ends.
nonisolated public struct PHPParser {
	/// Nested statements beyond this are skipped; keeps the recursion safe on small thread stacks.
	static let maxDepth = 128

	let source: [UInt8]
	let tokens: [PHPToken]
	/// Indices of tokens that are not whitespace, comments or long open tags.
	let significant: [Int32]
	/// Position in `significant`.
	var pos = 0
	var depth = 0
	/// Greater than zero inside a class body, where a visibility keyword ends an unclosed method.
	var classDepth = 0
	var nodes: [PHPNode] = []
	/// Nodes being built, each with its last attached child.
	var open: [(node: Int, lastChild: Int)] = []
	var diagnostics: [PHPDiagnostic] = []
	let deadline: ContinuousClock.Instant
	var ticks = 0
	var timedOut = false

	public static func parse(_ source: [UInt8], timeLimit: Duration = .seconds(1)) -> PHPSyntaxTree {
		var parser = PHPParser(source, timeLimit: timeLimit)
		parser.file()
		return PHPSyntaxTree(source: parser.source, tokens: parser.tokens, nodes: parser.nodes, diagnostics: parser.diagnostics)
	}

	private init(_ source: [UInt8], timeLimit: Duration) {
		self.source = source
		deadline = ContinuousClock.now + timeLimit
		var tokens: [PHPToken] = []
		var significant: [Int32] = []
		tokens.reserveCapacity(source.count / 4)
		significant.reserveCapacity(source.count / 6)
		source.withUnsafeBufferPointer { buffer in
			var lexer = PHPTokenizer(buffer)
			while true {
				let token = lexer.next()
				if token.kind == .eof { break }
				switch token.kind {
				case .whitespace, .comment, .docComment: break
				case .openTag where !(token.end - token.start == 3 && buffer[Int(token.start) + 2] == UInt8(ascii: "=")): break
				default: significant.append(Int32(tokens.count))
				}
				tokens.append(token)
			}
		}
		self.tokens = tokens
		self.significant = significant
		nodes.reserveCapacity(significant.count / 2)
	}

	mutating func file() {
		nodes.append(PHPNode(kind: .file, firstToken: 0, endToken: Int32(tokens.count)))
		open.append((0, -1))
		while !atEnd {
			statementList()
			// Only an unmatched terminator can stop the list before the end.
			if !atEnd { unexpectedToken() }
		}
		open.removeAll()
	}

	// MARK: Cursor

	var atEnd: Bool { pos >= significant.count }

	func token(_ n: Int = 0) -> PHPToken {
		let i = pos + n
		guard i >= 0, i < significant.count else {
			return PHPToken(kind: .eof, op: 0, start: Int32(truncatingIfNeeded: source.count), end: Int32(truncatingIfNeeded: source.count))
		}
		return tokens[Int(significant[i])]
	}

	func kind(_ n: Int = 0) -> PHPTokenKind { token(n).kind }

	/// True for the single-character or `PHPOp` operator.
	func isOp(_ op: UInt8, _ n: Int = 0) -> Bool {
		let t = token(n)
		return t.kind == .op && t.op == op
	}

	func isOp(_ c: Character, _ n: Int = 0) -> Bool { isOp(c.asciiValue ?? 0, n) }

	/// True for a multi-character operator with this text.
	func isOperator(_ text: StaticString, _ n: Int = 0) -> Bool {
		let t = token(n)
		guard t.kind == .op, Int(t.end - t.start) == text.utf8CodeUnitCount else { return false }
		return text.withUTF8Buffer { expected in
			expected.indices.allSatisfy { source[Int(t.start) + $0] == expected[$0] }
		}
	}

	func keyword(_ n: Int = 0) -> PHPKeyword? {
		let t = token(n)
		let length = Int(t.end - t.start)
		guard t.kind == .ident, length >= 2, length <= 15 else { return nil }
		return PHPKeyword.lookup[String(decoding: source[Int(t.start)..<Int(t.end)], as: UTF8.self).lowercased()]
	}

	mutating func advance() {
		guard !atEnd else { return }
		pos += 1
		ticks += 1
		if ticks & 1023 == 0, ContinuousClock.now > deadline {
			timedOut = true
			report(.timeLimit)
			pos = significant.count
		}
	}

	@discardableResult
	mutating func eat(_ c: Character) -> Bool {
		guard isOp(c) else { return false }
		advance()
		return true
	}

	@discardableResult
	mutating func eat(_ word: PHPKeyword) -> Bool {
		guard keyword() == word else { return false }
		advance()
		return true
	}

	mutating func expect(_ c: Character) {
		if !eat(c) { report(.expected(String(c))) }
	}

	mutating func expect(_ word: PHPKeyword) {
		if !eat(word) { report(.expected(word.rawValue)) }
	}

	/// `;` or a closing tag.
	mutating func terminator() {
		if eat(";") { return }
		if kind() == .closeTag { advance(); return }
		if !atEnd { report(.expected(";")) }
	}

	// MARK: Diagnostics and nodes

	/// A missing token is reported right after the previous one, anything else at the current one.
	mutating func report(_ code: PHPDiagnostic.Code) {
		if timedOut, code != .timeLimit { return }
		var start = token().start, end = token().end
		if case .expected = code, pos > 0 {
			start = token(-1).end
			end = start
		}
		if diagnostics.last?.start == start { return }
		diagnostics.append(PHPDiagnostic(code: code, start: start, end: end))
	}

	/// Index of the current token in `tokens`.
	var tokenIndex: Int32 { atEnd ? Int32(tokens.count) : significant[pos] }

	/// Builds a node from the current token to the last one consumed by `body`.
	mutating func node(_ kind: PHPNodeKind, _ body: (inout PHPParser) -> Void) {
		let index = nodes.count
		nodes.append(PHPNode(kind: kind, firstToken: tokenIndex, endToken: tokenIndex))
		if let parent = open.indices.last {
			if open[parent].lastChild < 0 {
				nodes[open[parent].node].firstChild = Int32(index)
			} else {
				nodes[open[parent].lastChild].nextSibling = Int32(index)
			}
			open[parent].lastChild = index
		}
		open.append((index, -1))
		let start = pos
		body(&self)
		open.removeLast()
		if pos > start { nodes[index].endToken = significant[pos - 1] + 1 }
	}

	/// Puts a new node around the last finished child of the current node; `body` adds its siblings.
	/// The wrapper takes over the child's slot, so the existing links stay valid.
	mutating func wrapLast(_ kind: PHPNodeKind, _ body: (inout PHPParser) -> Void) {
		guard let slot = open.last?.lastChild, slot >= 0 else { return body(&self) }
		let moved = nodes.count
		nodes.append(nodes[slot])
		nodes[slot] = PHPNode(kind: kind, firstToken: nodes[moved].firstToken, endToken: nodes[moved].endToken, firstChild: Int32(moved))
		open.append((slot, moved))
		body(&self)
		open.removeLast()
		if pos > 0 { nodes[slot].endToken = significant[pos - 1] + 1 }
	}

	mutating func setKind(_ kind: PHPNodeKind) {
		if let current = open.last?.node { nodes[current].kind = kind }
	}

	mutating func addModifiers(_ modifiers: PHPModifiers) {
		if let current = open.last?.node { nodes[current].modifiers.formUnion(modifiers) }
	}

	/// Consumes one token into an `.error` node.
	mutating func unexpectedToken() {
		report(.unexpected)
		node(.error) { $0.advance() }
	}

	/// A one-token name or keyword used as a name.
	mutating func name() {
		if kind() == .ident || kind() == .name {
			node(.name) { $0.advance() }
		} else {
			report(.expected("name"))
		}
	}

	mutating func variable() {
		if kind() == .variable {
			node(.variable) { $0.advance() }
		} else {
			report(.expected("variable"))
		}
	}

	mutating func nameList() {
		repeat { name() } while eat(",")
	}

	// MARK: Expressions

	/// Extra places where the surrounding construct ends an expression.
	struct ExpressionStops: OptionSet {
		let rawValue: UInt8
		static let arrow = Self(rawValue: 1)
		static let `as` = Self(rawValue: 2)
		static let hooks = Self(rawValue: 4)
	}

	/// Skips one expression as a balanced token run ending before `;`, `,`, a closing bracket,
	/// a closing tag, `:` outside a ternary, or one of `stops`.
	mutating func expression(_ stops: ExpressionStops = []) {
		if atExpressionEnd(ternaries: 0, stops: stops) {
			report(.expected("expression"))
			return
		}
		node(.expression) { p in
			var brackets: [UInt8] = []
			var ternaries = 0
			// `fn() => x` owns its arrow even where `=>` would end the expression.
			var arrowFunctions = 0
			// A closure signature at the top level, whose return type `:` must not end the expression.
			var inSignature = false
			while !p.atEnd {
				if brackets.isEmpty {
					if arrowFunctions > 0, p.isOperator("=>") {
						arrowFunctions -= 1
						p.advance()
						continue
					}
					if p.atExpressionEnd(ternaries: ternaries, stops: stops) { return }
					let word = p.isMemberName ? nil : p.keyword()
					if word == .fn { arrowFunctions += 1 }
					if word == .fn || word == .function { inSignature = true }
					if p.isOp("?") { ternaries += 1 }
					if p.isOp(":") { ternaries -= 1 }
				} else if p.isOp(";") || p.kind() == .closeTag, !brackets.contains(UInt8(ascii: "{")) {
					// Without an open brace (a closure body) `;` cannot be inside brackets.
					p.report(.expected(brackets.last == UInt8(ascii: "(") ? ")" : "]"))
					return
				}
				if p.keyword() == .implements, !p.isMemberName {
					p.implementsInExpression()
					continue
				}
				let t = p.token()
				if t.kind == .attrOpen {
					brackets.append(UInt8(ascii: "["))
				} else if t.kind == .op {
					switch t.op {
					case UInt8(ascii: "("), UInt8(ascii: "["), UInt8(ascii: "{"):
						brackets.append(t.op)
					case UInt8(ascii: ")"), UInt8(ascii: "]"), UInt8(ascii: "}"):
						let opener: UInt8 = t.op == UInt8(ascii: ")") ? UInt8(ascii: "(") : t.op == UInt8(ascii: "]") ? UInt8(ascii: "[") : UInt8(ascii: "{")
						if brackets.last != opener {
							p.report(.unexpected)
							return
						}
						brackets.removeLast()
					default: break
					}
				}
				p.advance()
				if inSignature, brackets.isEmpty, t.kind == .op, t.op == UInt8(ascii: ")"), p.keyword() != .use {
					inSignature = false
					if p.eat(":") { p.type() }
				}
			}
			if !brackets.isEmpty { p.report(.expected(brackets.last == UInt8(ascii: "(") ? ")" : brackets.last == UInt8(ascii: "[") ? "]" : "}")) }
		}
	}

	func atExpressionEnd(ternaries: Int, stops: ExpressionStops) -> Bool {
		let t = token()
		switch t.kind {
		case .eof, .closeTag, .inlineHTML: return true
		case .op:
			switch t.op {
			case UInt8(ascii: ";"), UInt8(ascii: ","), UInt8(ascii: ")"), UInt8(ascii: "]"), UInt8(ascii: "}"): return true
			case UInt8(ascii: ":"): return ternaries <= 0
			case UInt8(ascii: "{"): return stops.contains(.hooks) && atHookList()
			default: return stops.contains(.arrow) && isOperator("=>")
			}
		case .ident:
			// Member names after `->` and `::` may be any word.
			if isMemberName { return false }
			guard let word = keyword() else { return false }
			return word == .as ? stops.contains(.as) : word.onlyStartsStatement
		default: return false
		}
	}

	/// `implements A, B` of an anonymous class, whose commas do not end the expression.
	mutating func implementsInExpression() {
		repeat { advance() } while kind() == .ident || kind() == .name || isOp(",") && (kind(1) == .ident || kind(1) == .name)
	}

	/// True when the previous token is `->`, `?->` or `::`.
	var isMemberName: Bool { isOp(PHPOp.arrow, -1) || isOp(PHPOp.nullsafe, -1) || isOp(PHPOp.doubleColon, -1) }

	/// `( expression )` of a control structure.
	mutating func condition() {
		expect("(")
		expression()
		expect(")")
	}

	mutating func expressionList() {
		repeat { expression() } while eat(",")
	}

	/// Consumes a balanced `(` … `)` with one `.expression` per argument.
	mutating func argumentList() {
		node(.argumentList) { p in
			p.expect("(")
			while !p.atEnd, !p.isOp(")") {
				// The name of a named argument stays outside its expression.
				let before = p.pos
				if p.kind() == .ident, p.isOp(":", 1) { p.advance(); p.advance() }
				p.expression()
				if !p.eat(",") || p.pos == before { break }
			}
			p.expect(")")
		}
	}
}

/// Reserved and contextual words the parser dispatches on.
nonisolated public enum PHPKeyword: String, CaseIterable, Sendable {
	case abstract, `as`, `break`, `case`, `catch`, `class`, const, `continue`, declare, `default`, `do`, echo
	case `else`, elseif, enddeclare, endfor, endforeach, endif, endswitch, endwhile, `enum`, extends, final
	case finally, fn, `for`, foreach, function, global, goto, `if`, implements, insteadof, interface, namespace
	case `private`, protected, `public`, readonly, `return`, set, `static`, `switch`, trait, `try`, unset, use
	case `var`, `while`
	case haltCompiler = "__halt_compiler"

	static let lookup = Dictionary(uniqueKeysWithValues: allCases.map { ($0.rawValue, $0) })

	/// Words that cannot occur at the top level of an expression, so they end an unterminated one.
	var onlyStartsStatement: Bool {
		switch self {
		case .break, .catch, .const, .continue, .do, .echo, .else, .elseif, .for, .foreach, .global, .goto, .if,
		     .interface, .namespace, .private, .protected, .public, .return, .switch, .trait, .try, .unset, .while,
		     .enddeclare, .endfor, .endforeach, .endif, .endswitch, .endwhile:
			true
		default:
			false
		}
	}
}
