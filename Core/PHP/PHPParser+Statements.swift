nonisolated extension PHPParser {
	/// Statements up to `}`, one of the `ends` keywords or the end of input.
	mutating func statementList(until ends: [PHPKeyword] = []) {
		while !atEnd, !isOp("}") {
			if let word = keyword() {
				if ends.contains(word) { return }
				// A visibility keyword inside a class means the method body was not closed.
				if classDepth > 0, word == .public || word == .protected || word == .private { return }
			}
			let before = pos
			statement()
			if pos == before { unexpectedToken() }
		}
	}

	mutating func statement() {
		guard depth < Self.maxDepth else { return skipTooDeep() }
		depth += 1
		defer { depth -= 1 }

		switch kind() {
		case .closeTag: advance()
		case .inlineHTML: node(.inlineHTML) { $0.advance() }
		case .openTag: simpleStatement(.echo) { $0.expressionList() }
		case .attrOpen:
			if startsAttributedClosure { expressionStatement() } else { declaration() }
		case .op where isOp("{"): block()
		case .op where isOp(";"): node(.emptyStatement) { $0.advance() }
		case .ident: wordStatement()
		default: expressionStatement()
		}
	}

	private mutating func wordStatement() {
		guard let word = keyword() else {
			if isOp(":", 1) {
				node(.label) { $0.advance(); $0.advance() }
			} else {
				expressionStatement()
			}
			return
		}
		switch word {
		case .namespace: namespace()
		case .use: useDeclaration()
		case .const: node(.constDeclaration) { $0.advance(); $0.constElements(); $0.terminator() }
		case .function where kind(1) == .ident || (isOp("&", 1) && kind(2) == .ident): declaration()
		case .class, .interface, .trait, .enum:
			if kind(1) == .ident { declaration() } else { expressionStatement() }
		case .abstract, .final, .readonly:
			if let next = keyword(1), [.class, .abstract, .final, .readonly].contains(next) { declaration() } else { expressionStatement() }
		case .static where kind(1) == .variable: simpleStatement(.staticVariables) { $0.expressionList() }
		case .if: ifStatement()
		case .while: node(.whileStatement) { $0.advance(); $0.condition(); $0.body(until: .endwhile) }
		case .do: simpleStatement(.doWhile) { $0.body(); $0.expect(.while); $0.condition() }
		case .for: forStatement()
		case .foreach: foreachStatement()
		case .switch: switchStatement()
		case .try: tryStatement()
		case .break: simpleStatement(.breakStatement) { $0.optionalExpression() }
		case .continue: simpleStatement(.continueStatement) { $0.optionalExpression() }
		case .return: simpleStatement(.returnStatement) { $0.optionalExpression() }
		case .echo: simpleStatement(.echo) { $0.expressionList() }
		case .global: simpleStatement(.global) { $0.expressionList() }
		case .unset: simpleStatement(.unset) { $0.argumentList() }
		case .goto: simpleStatement(.goto) { $0.name() }
		case .declare: declareStatement()
		case .haltCompiler: node(.haltCompiler) { p in while !p.atEnd { p.advance() } }
		case .as, .case, .catch, .default, .else, .elseif, .enddeclare, .endfor, .endforeach, .endif, .endswitch, .endwhile,
		     .extends, .finally, .implements, .insteadof:
			unexpectedToken()
		default: expressionStatement()
		}
	}

	/// True when the attributes here belong to a closure rather than a declaration.
	private var startsAttributedClosure: Bool {
		var n = 0
		while kind(n) == .attrOpen {
			guard let end = closingBracket(n) else { return false }
			n = end + 1
		}
		if keyword(n) == .static { n += 1 }
		return keyword(n) == .fn || keyword(n) == .function && (isOp("(", n + 1) || isOp("&", n + 1) && isOp("(", n + 2))
	}

	/// Keyword (or `<?=`), `body` and the terminator.
	private mutating func simpleStatement(_ kind: PHPNodeKind, _ body: (inout PHPParser) -> Void) {
		node(kind) { p in
			p.advance()
			body(&p)
			p.terminator()
		}
	}

	mutating func expressionStatement() {
		if !startsExpression { return unexpectedToken() }
		node(.expressionStatement) { p in
			p.expression()
			p.terminator()
		}
	}

	private mutating func optionalExpression() {
		if startsExpression { expression() }
	}

	mutating func block() {
		node(.block) { p in
			guard p.eat("{") else { return p.report(.expected("{")) }
			p.statementList()
			p.expect("}")
		}
	}

	/// Body of a control structure: one statement, or `:` … `end…;`.
	private mutating func body(until end: PHPKeyword? = nil) {
		if let end, eat(":") {
			statementList(until: [end])
			expect(end)
			terminator()
		} else if atEnd || isOp("}") {
			report(.expected("statement"))
		} else {
			statement()
		}
	}

	/// Replaces too deeply nested code with one `.error` node: a braced block or the rest of a statement.
	mutating func skipTooDeep() {
		report(.tooDeep)
		node(.error) { p in
			var braces = 0
			while !p.atEnd {
				if p.isOp("{") {
					braces += 1
				} else if p.isOp("}") {
					if braces == 0 { return }
					braces -= 1
					if braces == 0 { return p.advance() }
				} else if p.isOp(";"), braces == 0 {
					return p.advance()
				}
				p.advance()
			}
		}
	}

	// MARK: Control structures

	private mutating func ifStatement() {
		node(.ifStatement) { p in
			p.advance()
			p.condition()
			if p.eat(":") { return p.alternativeIf() }
			p.body()
			while true {
				if p.keyword() == .elseif {
					p.node(.elseIfClause) { $0.advance(); $0.condition(); $0.body() }
				} else if p.keyword() == .else, p.keyword(1) == .if {
					// Kept flat so that long `else if` chains do not nest.
					p.node(.elseIfClause) { $0.advance(); $0.advance(); $0.condition(); $0.body() }
				} else {
					break
				}
			}
			if p.keyword() == .else {
				p.node(.elseClause) { $0.advance(); $0.body() }
			}
		}
	}

	private mutating func alternativeIf() {
		let ends: [PHPKeyword] = [.elseif, .else, .endif]
		statementList(until: ends)
		while keyword() == .elseif {
			node(.elseIfClause) { $0.advance(); $0.condition(); $0.expect(":"); $0.statementList(until: ends) }
		}
		if keyword() == .else {
			node(.elseClause) { $0.advance(); $0.expect(":"); $0.statementList(until: [.endif]) }
		}
		expect(.endif)
		terminator()
	}

	private mutating func forStatement() {
		node(.forStatement) { p in
			p.advance()
			p.expect("(")
			for part in 0..<3 {
				if !p.isOp(";"), !p.isOp(")") { p.expressionList() }
				if part < 2 { p.expect(";") }
			}
			p.close(")")
			p.body(until: .endfor)
		}
	}

	private mutating func foreachStatement() {
		node(.foreachStatement) { p in
			p.advance()
			p.expect("(")
			p.expression()
			p.expect(.as)
			p.expression()
			if p.isOperator("=>") {
				p.advance()
				p.expression()
			}
			p.close(")")
			p.body(until: .endforeach)
		}
	}

	private mutating func switchStatement() {
		node(.switchStatement) { p in
			p.advance()
			p.condition()
			let alternative = p.eat(":")
			if !alternative { p.expect("{") }
			// Templates close the tag between `switch` and the first `case`.
			if !p.eat(";"), p.kind() == .closeTag { p.advance() }
			while let word = p.keyword(), word == .case || word == .default {
				p.node(word == .case ? .caseClause : .defaultClause) { p in
					p.advance()
					if word == .case { p.expression() }
					if !p.eat(":"), !p.eat(";") { p.report(.expected(":")) }
					p.statementList(until: [.case, .default, .endswitch])
				}
			}
			if alternative {
				p.expect(.endswitch)
				p.terminator()
			} else {
				p.expect("}")
			}
		}
	}

	private mutating func tryStatement() {
		node(.tryStatement) { p in
			p.advance()
			p.block()
			var handled = false
			while p.keyword() == .catch {
				handled = true
				p.node(.catchClause) { p in
					p.advance()
					p.expect("(")
					p.type()
					if p.kind() == .variable { p.variable() }
					p.expect(")")
					p.block()
				}
			}
			if p.keyword() == .finally {
				handled = true
				p.node(.finallyClause) { $0.advance(); $0.block() }
			}
			if !handled { p.report(.expected("catch")) }
		}
	}

	private mutating func declareStatement() {
		node(.declare) { p in
			p.advance()
			p.expect("(")
			p.constElements()
			p.close(")")
			if p.isOp(";") || p.kind() == .closeTag {
				p.advance()
			} else {
				p.body(until: .enddeclare)
			}
		}
	}
}
