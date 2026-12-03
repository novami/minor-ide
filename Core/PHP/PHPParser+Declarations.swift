nonisolated extension PHPParser {
	// MARK: Namespaces, imports, constants

	mutating func namespace() {
		node(.namespace) { p in
			p.advance()
			if p.kind() == .ident || p.kind() == .name { p.name() }
			if p.eat("{") {
				p.statementList()
				p.expect("}")
			} else {
				p.terminator()
			}
		}
	}

	mutating func useDeclaration() {
		node(.useDeclaration) { p in
			p.advance()
			if !p.eat(.function) { p.eat(.const) }
			repeat {
				p.node(.useClause) { p in
					p.name()
					if p.isOp("\\"), p.isOp("{", 1) {
						p.advance()
						p.advance()
						p.groupedUseClauses()
					} else if p.eat(.as) {
						p.name()
					}
				}
			} while p.eat(",")
			p.terminator()
		}
	}

	private mutating func groupedUseClauses() {
		while !atEnd, !isOp("}") {
			let before = pos
			node(.useClause) { p in
				if !p.eat(.function) { p.eat(.const) }
				p.name()
				if p.eat(.as) { p.name() }
			}
			if !eat(",") || pos == before { break }
		}
		expect("}")
	}

	/// `[type] NAME = value, …`
	mutating func constElements() {
		if !isOp("=", 1) { type() }
		repeat {
			node(.constElement) { p in
				p.name()
				p.expect("=")
				p.expression()
			}
		} while eat(",")
	}

	// MARK: Attributes and modifiers

	mutating func attributes() {
		while kind() == .attrOpen {
			node(.attributeGroup) { p in
				p.advance()
				while !p.atEnd, !p.isOp("]") {
					let before = p.pos
					p.node(.attribute) { p in
						p.name()
						if p.isOp("(") { p.argumentList() }
					}
					if !p.eat(",") || p.pos == before { break }
				}
				p.expect("]")
			}
		}
	}

	/// Collects modifiers into the current node.
	mutating func modifiers() {
		while let word = keyword() {
			let modifier: PHPModifiers
			var setModifier: PHPModifiers?
			switch word {
			case .public, .var: (modifier, setModifier) = (.public, .publicSet)
			case .protected: (modifier, setModifier) = (.protected, .protectedSet)
			case .private: (modifier, setModifier) = (.private, .privateSet)
			case .static: modifier = .static
			case .abstract: modifier = .abstract
			case .final: modifier = .final
			case .readonly: modifier = .readonly
			default: return
			}
			advance()
			if let setModifier, isOp("("), keyword(1) == .set, isOp(")", 2) {
				advance()
				advance()
				advance()
				addModifiers(setModifier)
			} else {
				addModifiers(modifier)
			}
		}
	}

	// MARK: Types

	var atType: Bool { kind() == .ident || kind() == .name || isOp("?") || isOp("(") }

	/// A union of intersections (DNF). Never recursive.
	mutating func type() {
		let before = pos
		intersectionType()
		if pos > before, isOp("|") {
			wrapLast(.unionType) { p in
				while p.eat("|") { p.intersectionType() }
			}
		}
	}

	private mutating func intersectionType() {
		if eat("(") {
			namedIntersection()
			expect(")")
		} else if isOp("?") {
			node(.nullableType) { $0.advance(); $0.namedType() }
		} else {
			namedIntersection()
		}
	}

	private mutating func namedIntersection() {
		let before = pos
		namedType()
		// `Foo &$x` is a by-reference parameter, not an intersection.
		if pos > before, atIntersectionOperator {
			wrapLast(.intersectionType) { p in
				while p.atIntersectionOperator {
					p.advance()
					p.namedType()
				}
			}
		}
	}

	private var atIntersectionOperator: Bool { isOp("&") && (kind(1) == .ident || kind(1) == .name) }

	private mutating func namedType() {
		if kind() == .ident || kind() == .name {
			node(.namedType) { $0.advance() }
		} else {
			report(.expected("type"))
		}
	}

	// MARK: Functions

	/// A declaration that may start with attributes and modifiers.
	mutating func declaration() {
		node(.error) { p in
			p.attributes()
			p.modifiers()
			switch p.keyword() {
			case .function where p.kind(1) == .ident || p.isOp("&", 1) && p.kind(2) == .ident:
				p.setKind(.function)
				p.function()
			case .class: p.classLike(.classDeclaration)
			case .interface: p.classLike(.interfaceDeclaration)
			case .trait: p.classLike(.traitDeclaration)
			case .enum: p.classLike(.enumDeclaration)
			case .const:
				p.setKind(.constDeclaration)
				p.advance()
				p.constElements()
				p.terminator()
			default: p.report(.expected("declaration"))
			}
		}
	}

	/// From the `function` keyword to the end of the body.
	private mutating func function() {
		advance()
		if eat("&") { addModifiers(.byReference) }
		name()
		parameterList()
		if eat(":") {
			node(.returnType) { $0.type() }
		}
		if isOp("{") {
			block()
		} else {
			terminator()
		}
	}

	mutating func parameterList() {
		node(.parameterList) { p in
			guard p.eat("(") else { return p.report(.expected("(")) }
			while !p.atEnd, !p.isOp(")") {
				let before = p.pos
				p.parameter()
				if !p.eat(",") || p.pos == before { break }
			}
			p.close(")")
		}
	}

	private mutating func parameter() {
		node(.parameter) { p in
			p.attributes()
			p.modifiers()
			if p.atType { p.type() }
			if p.eat("&") { p.addModifiers(.byReference) }
			if p.isOperator("...") {
				p.advance()
				p.addModifiers(.variadic)
			}
			p.variable()
			if p.eat("=") { p.expression() }
			if p.isOp("{") { p.propertyHooks() }
		}
	}

	// MARK: Classes

	private mutating func classLike(_ kind: PHPNodeKind) {
		setKind(kind)
		advance()
		name()
		if kind == .enumDeclaration, eat(":") { type() }
		heritage()
		classBody()
	}

	/// `class(…) extends A implements B { … }` after `new`.
	mutating func anonymousClass() {
		// A class inside an expression costs several times the stack of other nesting.
		depth += 3
		defer { depth -= 3 }
		node(.anonymousClass) { p in
			p.attributes()
			p.modifiers()
			p.expect(.class)
			if p.isOp("(") { p.argumentList() }
			p.heritage()
			p.classBody()
		}
	}

	private mutating func heritage() {
		if keyword() == .extends {
			node(.extendsClause) { $0.advance(); $0.nameList() }
		}
		if keyword() == .implements {
			node(.implementsClause) { $0.advance(); $0.nameList() }
		}
	}

	private mutating func classBody() {
		node(.classBody) { p in
			guard p.eat("{") else { return p.report(.expected("{")) }
			p.classDepth += 1
			while !p.atEnd, !p.isOp("}") {
				// Another type or namespace means this body was not closed.
				if let word = p.keyword(), [.class, .interface, .trait, .namespace].contains(word), p.kind(1) == .ident { break }
				let before = p.pos
				if p.kind() == .variable || p.kind() == .attrOpen || p.atType { p.member() }
				if p.pos == before { p.unexpectedToken() }
			}
			p.classDepth -= 1
			p.expect("}")
		}
	}

	private mutating func member() {
		node(.error) { p in
			p.attributes()
			p.modifiers()
			switch p.keyword() {
			case .use: p.traitUse()
			case .case:
				p.setKind(.enumCase)
				p.advance()
				p.name()
				if p.eat("=") { p.expression() }
				p.terminator()
			case .const:
				p.setKind(.classConst)
				p.advance()
				p.constElements()
				p.terminator()
			case .function:
				p.setKind(.method)
				p.function()
			default:
				if p.atType || p.kind() == .variable {
					p.property()
				} else {
					p.report(.expected("member"))
				}
			}
		}
	}

	private mutating func property() {
		if kind() != .variable { type() }
		guard kind() == .variable else {
			report(.expected("variable"))
			return skipBrokenMember()
		}
		setKind(.property)
		repeat {
			node(.propertyElement) { p in
				p.variable()
				if p.eat("=") { p.expression() }
			}
		} while eat(",")
		if isOp("{") {
			propertyHooks()
		} else {
			terminator()
		}
	}

	/// Skips past the next `;` or braced block, stopping before the end of the class or another member.
	private mutating func skipBrokenMember() {
		var braces = 0
		while !atEnd {
			if braces == 0 {
				if isOp("}") { return }
				if eat(";") { return }
				if let word = keyword(), [.public, .protected, .private, .function, .const].contains(word) { return }
			}
			if isOp("{") { braces += 1 }
			if isOp("}") {
				braces -= 1
				if braces == 0 { return advance() }
			}
			advance()
		}
	}

	/// `{ get => …; set(Type $value) { … } }`
	private mutating func propertyHooks() {
		// Hooks contain parameters, which may have hooks again.
		guard depth < Self.maxDepth else { return skipTooDeep() }
		depth += 1
		defer { depth -= 1 }
		expect("{")
		while !atEnd, !isOp("}") {
			let before = pos
			node(.propertyHook) { p in
				p.attributes()
				p.modifiers()
				if p.eat("&") { p.addModifiers(.byReference) }
				p.name()
				if p.isOp("(") { p.parameterList() }
				if p.isOperator("=>") {
					p.advance()
					p.expression()
					p.terminator()
				} else if p.isOp("{") {
					p.block()
				} else {
					p.terminator()
				}
			}
			if pos == before { break }
		}
		expect("}")
	}

	/// True at a `{` that opens property hooks rather than a closure body.
	func atHookList() -> Bool {
		if kind(1) == .attrOpen || isOp("&", 1) || keyword(1) == .set || keyword(1) == .final { return true }
		let t = token(1)
		return t.kind == .ident && String(decoding: source[Int(t.start)..<Int(t.end)], as: UTF8.self).lowercased() == "get"
	}

	private mutating func traitUse() {
		setKind(.traitUse)
		advance()
		nameList()
		guard eat("{") else { return terminator() }
		while !atEnd, !isOp("}") {
			node(.traitAdaptation) { p in
				while !p.atEnd, !p.isOp(";"), !p.isOp("}") { p.advance() }
				p.terminator()
			}
		}
		expect("}")
	}
}
