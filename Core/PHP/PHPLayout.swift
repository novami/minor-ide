/// The app's own formatting of PHP by PSR-12, for projects without a formatter. It changes only
/// whitespace, line breaks, the indentation of doc comments and the case of keywords, and checks
/// that at the end: a result with any other difference is thrown away.
///
/// It keeps what PSR-12 leaves open: line breaks inside expressions, aligned operators, blank lines
/// between members and closures on one line. It does not add tokens (braces, visibility) and does not
/// wrap long lines.
nonisolated public enum PHPLayout {
	public enum Failure: Error, Equatable {
		case syntaxError
		/// Templates mix code with text whose whitespace matters.
		case template
		/// The check at the end failed.
		case changedCode
	}

	/// `source` formatted, indented by `unit` (a tab or spaces). Lines end with "\n".
	public static func format(_ source: String, unit: String) -> Result<String, Failure> {
		let tree = PHPParser.parse(Array(source.utf8), timeLimit: .seconds(5))
		guard !tree.tokens.isEmpty else { return .success(source) }
		guard isCodeOnly(tree) else { return .failure(.template) }
		guard tree.diagnostics.isEmpty else { return .failure(.syntaxError) }
		var writer = PHPLayoutWriter(PHPLayoutRules(tree), unit: Array(unit.utf8))
		let result = writer.write()
		guard fingerprint(tree) == fingerprint(PHPParser.parse(result, timeLimit: .seconds(5))) else { return .failure(.changedCode) }
		return .success(String(decoding: result, as: UTF8.self))
	}

	/// One `<?php` at the start (a `#!` line may come first), at most one `?>` at the end.
	private static func isCodeOnly(_ tree: PHPSyntaxTree) -> Bool {
		var tokens = tree.tokens[...]
		if let first = tokens.first, first.kind == .inlineHTML, tree.text(of: first).hasPrefix("#!"),
		   tree.text(of: first).filter(\.isNewline).count == 1 { tokens.removeFirst() }
		guard let open = tokens.popFirst(), open.kind == .openTag, open.end - open.start >= 5 else { return false }
		if tokens.last?.kind == .closeTag { tokens.removeLast() }
		return !tokens.contains { [.inlineHTML, .openTag, .closeTag].contains($0.kind) }
			&& !tree.nodes.contains { $0.kind == .haltCompiler }
	}

	/// What must stay the same: every token but whitespace.
	private static func fingerprint(_ tree: PHPSyntaxTree) -> [[UInt8]] {
		let names = PHPLayoutRules.lowercased(in: tree)
		return tree.tokens.enumerated().compactMap { index, token in
			var text = tree.source[Int(token.start)..<Int(token.end)]
			switch token.kind {
			case .whitespace: return nil
			case .openTag: return Array(text.prefix(5))
			case .comment, .docComment:
				// Lines of a comment may be indented differently.
				return text.split(separator: 0x0A, omittingEmptySubsequences: false).flatMap { $0.drop { $0 == 0x20 || $0 == 0x09 } + [0x0A] }
			default:
				if names.contains(index) { text = Array(tree.text(of: token).lowercased().utf8)[...] }
				return Array(text)
			}
		}
	}
}

/// What stands between a token and the one before it.
nonisolated enum PHPSpacing: Equatable {
	/// Nothing, a line break stays.
	case tight
	/// One space, a line break stays.
	case spaced
	/// One space at least, so that aligned operators stay, or a line break.
	case atLeast
	/// One space, a line break goes.
	case joined
	/// From `least` to `most` line breaks.
	case line(least: Int, most: Int)
	/// Several spaces become one.
	case collapsed
	case verbatim
}

/// Reads the syntax tree once and says what belongs before each token.
nonisolated struct PHPLayoutRules {
	/// The indentation inside a bracket or a body.
	struct Scope {
		/// The token that ends it, which is the closing bracket unless `isVirtual`.
		let end: Int
		/// Statements rather than a list divided by commas.
		let holdsStatements: Bool
		/// A body without braces, or after a colon.
		var isVirtual = false
	}

	static let mostBreaks = 3

	let tree: PHPSyntaxTree
	private(set) var before: [Int: PHPSpacing] = [:]
	private(set) var after: [Int: PHPSpacing] = [:]
	/// Tokens starting a statement or a member.
	private(set) var starts: Set<Int> = []
	/// Tokens as far from the edge as the statement they belong to: `{`, `else`, what follows an attribute.
	private(set) var aligned: Set<Int> = []
	/// Scopes by the token that opens them.
	private(set) var scopes: [Int: [Scope]] = [:]
	let lowercase: Set<Int>
	/// Braces with nothing else on their lines.
	private var blockBraces: Set<Int> = []

	init(_ tree: PHPSyntaxTree) {
		self.tree = tree
		lowercase = Self.lowercased(in: tree)
		readTokens()
		var stack = [(node: 0, parent: 0)]
		while let (node, parent) = stack.popLast() {
			read(node, in: parent)
			stack.append(contentsOf: tree.children(of: node).reversed().map { ($0, node) })
		}
		readHeader()
		// Whitespace inside a string is a part of it.
		for node in tree.nodes where node.kind == .interpolatedString {
			for token in Int(node.firstToken) + 1..<max(Int(node.endToken), Int(node.firstToken) + 1) {
				before[token] = .verbatim
				scopes[token] = nil
			}
		}
	}

	// MARK: Tokens

	func isOp(_ token: Int, _ character: Character) -> Bool {
		tree.tokens.indices.contains(token) && tree.tokens[token].kind == .op && tree.tokens[token].op == character.asciiValue
	}

	private func text(_ token: Int) -> String { tree.text(of: tree.tokens[token]) }

	func next(_ token: Int) -> Int {
		var i = token + 1
		while i < tree.tokens.count, tree.tokens[i].isTrivia { i += 1 }
		return i
	}

	private func previous(_ token: Int) -> Int {
		var i = token - 1
		while i > 0, tree.tokens[i].isTrivia { i -= 1 }
		return i
	}

	private func first(_ node: Int) -> Int { Int(tree.nodes[node].firstToken) }
	private func last(_ node: Int) -> Int { Int(tree.nodes[node].endToken) - 1 }

	/// Whether the source breaks the line somewhere between two tokens.
	private func breaks(_ from: Int, _ to: Int) -> Bool {
		from < to && tree.source[Int(tree.tokens[from].end)..<Int(tree.tokens[to].start)].contains(0x0A)
	}

	/// The tokens of a node that belong to none of its children.
	private func own(_ node: Int) -> [Int] {
		var result: [Int] = []
		var i = first(node)
		for child in tree.children(of: node) {
			while i < first(child) { result.append(i); i += 1 }
			i = max(i, last(child) + 1)
		}
		while i <= last(node) { result.append(i); i += 1 }
		return result.filter { !tree.tokens[$0].isTrivia }
	}

	/// Brackets, commas, semicolons and access operators read the same everywhere.
	private mutating func readTokens() {
		var open: [Int] = []
		for (i, token) in tree.tokens.enumerated() {
			if token.kind == .attrOpen { open.append(i) }
			guard token.kind == .op else { continue }
			switch token.op {
			case UInt8(ascii: "("), UInt8(ascii: "["), UInt8(ascii: "{"):
				open.append(i)
				if token.op == UInt8(ascii: "(") { after[i] = .tight }
			case UInt8(ascii: ")"), UInt8(ascii: "]"), UInt8(ascii: "}"):
				if token.op == UInt8(ascii: ")") { before[i] = .tight }
				if let start = open.popLast() { scopes[start] = [Scope(end: i, holdsStatements: false)] }
			case UInt8(ascii: ","):
				before[i] = .tight
				after[i] = .spaced
			case UInt8(ascii: ";"): before[i] = .tight
			case PHPOp.arrow, PHPOp.nullsafe, PHPOp.doubleColon:
				before[i] = .tight
				after[i] = .tight
			default: break
			}
		}
	}

	// MARK: Nodes

	private mutating func read(_ node: Int, in parent: Int) {
		let kind = tree.nodes[node].kind
		let children = tree.children(of: node)
		switch kind {
		case .file: statements(children)
		case .namespace:
			if let brace = own(node).first(where: { isOp($0, "{") }) {
				before[brace] = .joined
				body(brace, children.filter { tree.nodes[$0].kind != .name })
			}
		case .block: block(node, in: parent)
		case .classBody: classBody(node, in: parent)
		case .traitUse:
			if let brace = own(node).first(where: { isOp($0, "{") }) {
				before[brace] = .joined
				body(brace, children.filter { tree.nodes[$0].kind == .traitAdaptation })
			}
		case .ifStatement, .elseIfClause, .elseClause, .whileStatement, .forStatement, .foreachStatement, .switchStatement,
		     .declare, .doWhile, .catchClause, .finallyClause:
			control(node, kind, children)
		case .caseClause, .defaultClause: clause(node, kind, children)
		case .function, .method, .closure, .arrowFunction: function(node, kind)
		case .closureUse: around(first(node), before: .spaced, after: .spaced)
		case .argumentList where isOp(first(node), "("):
			before[first(node)] = tree.nodes[parent].kind == .anonymousClass ? .collapsed : .tight
		case .arrayAccess: own(node).first.map { before[$0] = .tight }
		case .arrayLiteral, .listExpression:
			if tree.tokens[first(node)].kind == .ident { before[next(first(node))] = .tight }
		case .matchExpression: match(node)
		case .binary, .assignment, .ternary, .arrayElement, .matchArm, .parameter, .propertyElement, .constElement, .enumCase, .yieldExpression:
			operators(node, kind, in: parent)
		case .unionType, .intersectionType: own(node).forEach { around($0, before: .tight, after: .tight) }
		case .nullableType: after[first(node)] = .tight
		case .enumDeclaration:
			own(node).filter { isOp($0, ":") }.forEach { around($0, before: .tight, after: .spaced) }
		case .argument, .label:
			own(node).filter { isOp($0, ":") }.forEach { around($0, before: .tight, after: .spaced) }
		case .postfix: before[last(node)] = .tight
		case .unary where ["++", "--"].contains(text(first(node))): after[first(node)] = .tight
		case .attributeGroup:
			// A parameter's attribute may share the line, one of a declaration has whatever it has.
			aligned.insert(next(last(node)))
		case .property: hooks(node, children)
		case .propertyHook: hook(node)
		default: break
		}
	}

	private mutating func around(_ token: Int, before rule: PHPSpacing, after next: PHPSpacing) {
		before[token] = rule
		after[token] = next
	}

	/// Each on a line of its own.
	private mutating func statements(_ nodes: [Int]) {
		for node in nodes {
			let token = first(node)
			starts.insert(token)
			if tree.nodes[node].kind == .emptyStatement { continue }
			before[token] = .line(least: 1, most: Self.mostBreaks)
		}
	}

	/// What braces hold, on lines of its own, without blank lines at the braces.
	private mutating func body(_ brace: Int, _ nodes: [Int], onOneLine: Bool = false) {
		guard let end = scopes[brace]?.first?.end else { return }
		scopes[brace] = [Scope(end: end, holdsStatements: true)]
		if onOneLine {
			nodes.forEach { starts.insert(first($0)) }
			nodes.forEach { before[first($0)] = .spaced }
			before[end] = nodes.isEmpty ? .tight : .spaced
			return
		}
		statements(nodes)
		blockBraces.formUnion([brace, end])
		before[end] = .line(least: 1, most: 1)
		if let node = nodes.first { before[first(node)] = .line(least: 1, most: 1) }
	}

	/// Whether the braces and what they hold are on one line now. PSR-12 lets short closures be.
	private func isOnOneLine(_ brace: Int, _ nodes: [Int]) -> Bool {
		guard let end = scopes[brace]?.first?.end else { return false }
		return !breaks(brace, end) && !tree.tokens[brace..<end].contains { $0.kind == .comment } && !needsLines(nodes)
	}

	/// Whether something in the nodes has braces that go on lines of their own.
	private func needsLines(_ nodes: [Int]) -> Bool {
		var stack = nodes.map { (node: $0, isClosure: false) }
		while let (node, isClosure) = stack.popLast() {
			let kind = tree.nodes[node].kind
			if kind == .switchStatement || kind == .block && !isClosure { return true }
			if kind == .classBody, next(first(node)) != last(node) { return true }
			stack += tree.children(of: node).map { ($0, kind == .closure || kind == .propertyHook) }
		}
		return false
	}

	private mutating func block(_ node: Int, in parent: Int) {
		let brace = first(node), kind = tree.nodes[parent].kind
		body(brace, tree.children(of: node), onOneLine: (kind == .closure || kind == .propertyHook) && isOnOneLine(brace, tree.children(of: node)))
		switch kind {
		case .file, .block, .caseClause, .defaultClause, .namespace: break // a statement by itself
		case .function, .method: declarationBrace(brace, parameters: tree.child(parent, .parameterList))
		default: before[brace] = .joined
		}
	}

	/// On the next line, after parameters on several lines right behind them.
	private mutating func declarationBrace(_ brace: Int, parameters: Int?) {
		aligned.insert(brace)
		let isWrapped = parameters.map { breaks(previous(last($0)), last($0)) } ?? false
		before[brace] = isWrapped ? .joined : .line(least: 1, most: 1)
	}

	private mutating func classBody(_ node: Int, in parent: Int) {
		let brace = first(node), isAnonymous = tree.nodes[parent].kind == .anonymousClass
		body(brace, tree.children(of: node), onOneLine: isAnonymous && next(brace) == last(node) && isOnOneLine(brace, []))
		aligned.insert(brace)
		// The brace of an anonymous class moves down only behind a wrapped list of interfaces.
		let isWrapped = tree.child(parent, .implementsClause).map { breaks(first($0), last($0)) } ?? false
		before[brace] = isAnonymous && !isWrapped ? .joined : .line(least: 1, most: 1)
	}

	private mutating func function(_ node: Int, _ kind: PHPNodeKind) {
		if let list = tree.child(node, .parameterList) {
			before[first(list)] = kind == .closure ? .spaced : kind == .arrowFunction ? .collapsed : .tight
		}
		if let type = tree.child(node, .returnType) { around(previous(first(type)), before: .tight, after: .spaced) }
		if kind == .arrowFunction { own(node).filter { text($0) == "=>" }.forEach { around($0, before: .atLeast, after: .atLeast) } }
	}

	// MARK: Control structures

	private mutating func control(_ node: Int, _ kind: PHPNodeKind, _ children: [Int]) {
		let own = own(node)
		// `else if` is two words.
		let paren = own.first { isOp($0, "(") }
		if let paren { before[paren] = kind == .declare ? .tight : .spaced }
		if [.elseIfClause, .elseClause, .catchClause, .finallyClause].contains(kind) { continues(first(node)) }
		if kind == .foreachStatement {
			own.filter { ["as", "=>"].contains(text($0).lowercased()) }.forEach { around($0, before: .spaced, after: .spaced) }
		}
		if kind == .forStatement {
			own.filter { isOp($0, ";") }.forEach { after[$0] = isOp(next($0), ";") || isOp(next($0), ")") ? .tight : .spaced }
		}
		if kind == .doWhile, let word = own.last(where: { text($0).lowercased() == "while" }) { continues(word) }
		if kind == .switchStatement, let brace = own.first(where: { isOp($0, "{") }) {
			before[brace] = .joined
			return body(brace, children.filter { [.caseClause, .defaultClause].contains(tree.nodes[$0].kind) })
		}
		guard kind != .catchClause, kind != .finallyClause else { return }

		// The body follows the condition, or the word when there is none.
		let head = kind == .elseClause || kind == .doWhile ? first(node) : paren.flatMap { scopes[$0]?.first?.end } ?? first(node)
		let follows = next(head)
		if isOp(follows, ":") {
			before[follows] = .tight
			let clause = children.first { [.elseIfClause, .elseClause].contains(tree.nodes[$0].kind) }
			let inside = children.filter { first($0) > follows && ![.elseIfClause, .elseClause].contains(tree.nodes[$0].kind) }
			// Up to the next clause, `endif;` and the like, or what follows the clause.
			let isClause = kind == .elseIfClause || kind == .elseClause
			let end = clause.map(first) ?? (isClause ? next(last(node)) : previous(last(node)))
			scopes[follows, default: []].append(Scope(end: end, holdsStatements: true, isVirtual: true))
			statements(inside)
			before[end] = .line(least: 1, most: Self.mostBreaks)
		} else if let statement = children.first(where: { first($0) == follows }), tree.nodes[statement].kind != .block,
		          tree.nodes[statement].kind != .emptyStatement {
			// Braces are not added, the statement stays where it is.
			starts.insert(follows)
			scopes[head, default: []].append(Scope(end: next(last(statement)), holdsStatements: true, isVirtual: true))
		}
	}

	/// `else`, `catch` and others go on behind the brace before them.
	private mutating func continues(_ token: Int) {
		aligned.insert(token)
		before[token] = isOp(previous(token), "}") ? .joined : .line(least: 1, most: 1)
	}

	private mutating func clause(_ node: Int, _ kind: PHPNodeKind, _ children: [Int]) {
		let colon = kind == .caseClause ? children.first.map { next(last($0)) } ?? first(node) : next(first(node))
		before[colon] = .tight
		scopes[colon, default: []].append(Scope(end: next(last(node)), holdsStatements: true, isVirtual: true))
		let inside = kind == .caseClause ? Array(children.dropFirst()) : children
		statements(inside)
		// `case 1: return 2;` may stay on one line.
		if !breaks(first(node), last(node)), !needsLines(inside) { inside.forEach { before[first($0)] = .spaced } }
	}

	private mutating func match(_ node: Int) {
		let own = own(node)
		own.first { isOp($0, "(") }.map { before[$0] = .spaced }
		own.first { isOp($0, "{") }.map { before[$0] = .joined }
	}

	// MARK: Members and operators

	private mutating func operators(_ node: Int, _ kind: PHPNodeKind, in parent: Int) {
		if kind == .constElement, tree.nodes[parent].kind == .declare {
			return own(node).forEach { around($0, before: .tight, after: .tight) }
		}
		if kind == .parameter { hooks(node, tree.children(of: node)) }
		let isExpression = kind == .binary || kind == .assignment || kind == .ternary
		let own = own(node).filter { isExpression || ["=", "=>"].contains(text($0)) }
		for token in own { around(token, before: .atLeast, after: .atLeast) }
		if kind == .ternary, own.count == 2, next(own[0]) == own[1] { around(own[1], before: .tight, after: .atLeast) }
	}

	private mutating func hooks(_ node: Int, _ children: [Int]) {
		guard let brace = own(node).first(where: { isOp($0, "{") }) else { return }
		before[brace] = .joined
		let hooks = children.filter { tree.nodes[$0].kind == .propertyHook }
		body(brace, hooks, onOneLine: isOnOneLine(brace, hooks))
	}

	private mutating func hook(_ node: Int) {
		own(node).filter { text($0) == "=>" }.forEach { around($0, before: .atLeast, after: .atLeast) }
		if let list = tree.child(node, .parameterList) { before[first(list)] = .tight }
	}

	/// One blank line after the opening tag, `declare`, the namespace and the imports.
	private mutating func readHeader() {
		let blank = PHPSpacing.line(least: 2, most: 2)
		var lists = [tree.children(of: 0)]
		lists += tree.children(of: 0, .namespace).map { tree.children(of: $0).filter { tree.nodes[$0].kind != .name } }.filter { !$0.isEmpty }
		for list in lists {
			for (node, following) in zip(list, list.dropFirst()) {
				let kind = tree.nodes[node].kind, other = tree.nodes[following].kind
				let isHeader = kind == .namespace && isOp(last(node), ";") || kind == .useDeclaration
					|| kind == .declare && tree.child(node, .block) == nil && isOp(last(node), ";")
				guard isHeader || other == .useDeclaration else { continue }
				before[first(following)] = kind == .useDeclaration && other == .useDeclaration ? .line(least: 1, most: 2) : blank
			}
		}
		if let open = tree.tokens.firstIndex(where: { $0.kind == .openTag }), next(open) < tree.tokens.count { before[next(open)] = blank }
	}

	func isBlockStart(_ token: Int) -> Bool { blockBraces.contains(token) && isOp(token, "{") }
	func isBlockEnd(_ token: Int) -> Bool { blockBraces.contains(token) && isOp(token, "}") }

	// MARK: Case

	private static let builtinTypes: Set<String> = [
		"array", "bool", "callable", "false", "float", "int", "iterable", "mixed", "never", "null", "object",
		"parent", "self", "static", "string", "true", "void",
	]

	/// Keywords, built-in types and `true`, `false` and `null`, which PSR-12 writes in lowercase.
	static func lowercased(in tree: PHPSyntaxTree) -> Set<Int> {
		var names: Set<Int> = []
		var result: Set<Int> = []
		var stack = [(node: 0, parent: 0, isFirst: true, isOnly: true)]
		while let (node, parent, isFirst, isOnly) = stack.popLast() {
			let token = Int(tree.nodes[node].firstToken)
			switch tree.nodes[node].kind {
			case .label, .traitAdaptation: names.formUnion(token..<Int(tree.nodes[node].endToken))
			case .literal: names.insert(token)
			case .namedType:
				names.insert(token)
				if builtinTypes.contains(tree.text(of: node).lowercased()) { result.insert(token) }
			case .name:
				names.insert(token)
				guard ["true", "false", "null"].contains(tree.text(of: node).lowercased()) else { break }
				switch tree.nodes[parent].kind {
				case .methodCall, .propertyFetch, .staticCall, .staticPropertyFetch, .classConstFetch, .call, .function, .method, .useClause,
				     .namespace, .goto, .attribute, .propertyHook, .newExpression, .classDeclaration, .interfaceDeclaration,
				     .traitDeclaration, .enumDeclaration, .extendsClause, .implementsClause, .traitUse: break
				case .constElement, .enumCase: if !isFirst { result.insert(token) }
				case .argument: if !isFirst || isOnly { result.insert(token) }
				default: result.insert(token)
				}
			default: break
			}
			let children = tree.children(of: node)
			for (n, child) in children.enumerated() { stack.append((child, node, n == 0, children.count == 1)) }
		}
		for (i, token) in tree.tokens.enumerated() where token.kind == .ident && !names.contains(i) {
			if PHPKeyword.lookup[tree.text(of: token).lowercased()] != nil { result.insert(i) }
		}
		return result
	}
}

/// Writes the tokens with the whitespace the rules ask for.
nonisolated private struct PHPLayoutWriter {
	private struct Frame {
		let scope: PHPLayoutRules.Scope
		/// The indentation of the line that opened it.
		let line: Int
		var inner: Int { scope.end < 0 ? 0 : line + 1 }
		/// The statement or list element being written.
		var element: (line: Int, column: Int, startsLine: Bool)?
		/// A list waits for its next element.
		var isPending = true
	}

	private let rules: PHPLayoutRules
	private let unit: [UInt8]
	private var output: [UInt8] = []
	private var frames = [Frame(scope: .init(end: -1, holdsStatements: true), line: 0)]
	/// The indentation of the line being written.
	private var line = 0

	init(_ rules: PHPLayoutRules, unit: [UInt8]) {
		(self.rules, self.unit) = (rules, unit)
		output.reserveCapacity(rules.tree.source.count + rules.tree.source.count / 8)
	}

	private var tree: PHPSyntaxTree { rules.tree }

	mutating func write() -> [UInt8] {
		let tokens = tree.tokens
		var previous: Int?
		var i = 0
		while i < tokens.count {
			// Comments up to the next token of the code.
			var comments: [Int] = []
			while i < tokens.count, tokens[i].isTrivia {
				if tokens[i].kind != .whitespace { comments.append(i) }
				i += 1
			}
			write(comments, then: i < tokens.count ? i : nil, after: previous)
			previous = i
			i += 1
		}
		if tokens.last?.kind != .closeTag { output.append(0x0A) }
		return output
	}

	/// The source between two tokens. The break after `<?php` belongs to the token itself.
	private func gap(_ from: Int, _ to: Int) -> ArraySlice<UInt8> {
		let isOpenTag = tree.tokens[from].kind == .openTag
		return tree.source[(isOpenTag ? Int(tree.tokens[from].start) + 5 : Int(tree.tokens[from].end))..<Int(tree.tokens[to].start)]
	}

	private mutating func write(_ comments: [Int], then token: Int?, after previous: Int?) {
		guard let previous else {
			comments.forEach { copy($0) }
			if let token { copy(token); opened(token) }
			return
		}
		let rule = token.map { rules.before[$0] ?? rules.after[previous] ?? .collapsed } ?? .line(least: 0, most: PHPLayoutRules.mostBreaks)
		guard !comments.isEmpty else {
			guard let token else { return }
			return place(token, rule, gap(previous, token))
		}

		var wanted: (least: Int, most: Int)? = if case .line(let least, let most) = rule { (least, most) } else { nil }
		var left = previous
		for comment in comments {
			let old = gap(left, comment), breaks = old.count { $0 == 0x0A }
			if breaks == 0, tree.tokens[left].kind != .openTag, !endsLine(left) {
				// Behind the code, where it may be aligned with others.
				output += old.isEmpty && !output.isEmpty && ![0x28, 0x5B].contains(output[output.count - 1]) ? [0x20] : Array(old)
				copy(comment)
			} else {
				var count = min(max(breaks, 1), PHPLayoutRules.mostBreaks)
				if left == previous, rules.isBlockStart(previous) { count = 1 } else if let wanted { count = min(max(count, wanted.least), wanted.most) }
				wanted = nil
				breakLine(count, indentation(of: token, isComment: true))
				copy(comment, isIndented: true)
			}
			left = comment
		}
		guard let token else { return }
		let old = gap(left, token), breaks = old.count { $0 == 0x0A }
		if breaks == 0, !endsLine(left), wanted == nil || tree.tokens[left].kind == .comment && left != comments.first {
			return place(token, old.isEmpty ? .tight : .spaced, old)
		}
		var count = min(max(breaks, 1), PHPLayoutRules.mostBreaks)
		if rules.isBlockEnd(token) { count = 1 } else if let wanted { count = min(max(count, wanted.least), wanted.most) }
		place(token, .line(least: count, most: count), old)
	}

	/// A comment that runs to the end of its line.
	private func endsLine(_ token: Int) -> Bool {
		guard tree.tokens[token].kind == .comment else { return false }
		let start = Int(tree.tokens[token].start)
		return tree.source[start] == UInt8(ascii: "#") || tree.source[start + 1] == UInt8(ascii: "/")
	}

	/// Writes a token of the code with what belongs before it.
	private mutating func place(_ token: Int, _ rule: PHPSpacing, _ old: ArraySlice<UInt8>) {
		let breaks = old.count { $0 == 0x0A }
		var startsLine = false
		func kept(_ spaces: [UInt8]) -> [UInt8]? { breaks > 0 ? nil : spaces }
		let spaces: [UInt8]? = switch rule {
		case .verbatim: Array(old)
		case .joined: [0x20]
		case .line: nil
		case .tight: kept([])
		case .spaced: kept([0x20])
		case .atLeast: kept(old.isEmpty ? [0x20] : Array(old))
		case .collapsed: kept(old.isEmpty ? [] : [0x20])
		}
		if let spaces {
			output += spaces
		} else {
			var count = min(max(breaks, 1), PHPLayoutRules.mostBreaks)
			if case .line(let least, let most) = rule { count = min(max(breaks, least), most) }
			breakLine(count, indentation(of: token, isComment: false, column: column(old)))
			startsLine = true
		}
		closed(token)
		if var frame = frames.last {
			let begins = frame.scope.holdsStatements ? rules.starts.contains(token) : frame.isPending
			if begins {
				frame.element = (line, startsLine ? column(old) : 0, startsLine)
				frame.isPending = false
			}
			if !frame.scope.holdsStatements, rules.isOp(token, ",") { frame.isPending = true }
			frames[frames.count - 1] = frame
		}
		copy(token)
		opened(token)
	}

	/// How far from the edge the source has what follows this whitespace.
	private func column(_ whitespace: ArraySlice<UInt8>) -> Int {
		let start = whitespace.lastIndex(of: 0x0A).map { $0 + 1 } ?? whitespace.startIndex
		return whitespace[start...].reduce(0) { $0 + ($1 == 0x09 ? 4 : 1) }
	}

	// MARK: Indentation

	private mutating func closed(_ token: Int) {
		while frames.count > 1, let frame = frames.last, frame.scope.end == token { frames.removeLast() }
	}

	private mutating func opened(_ token: Int) {
		for scope in rules.scopes[token] ?? [] { frames.append(Frame(scope: scope, line: line)) }
	}

	/// The indentation of a line that starts with `token`, or with a comment before it.
	private func indentation(of token: Int?, isComment: Bool, column: Int = 0) -> Int {
		guard let token, var frame = frames.last else { return 0 }
		let innermost = frame
		var top = frames.count - 1
		var ended: Frame?
		while top > 0, frame.scope.isVirtual, frame.scope.end == token {
			ended = frame
			top -= 1
			frame = frames[top]
		}
		if top > 0, frame.scope.end == token { return isComment ? innermost.inner : frame.line }
		if let ended { return ended.line }
		if frame.scope.holdsStatements ? rules.starts.contains(token) : frame.isPending { return frame.inner }
		guard let element = frame.element else { return frame.inner }
		if rules.aligned.contains(token) { return element.line }
		// The rest of a statement is one level deeper. In a list it stays level with the element when it
		// was, as conditions over several lines are written.
		if frame.scope.holdsStatements { return element.line + 1 }
		return element.startsLine && column > element.column ? element.line + 1 : frame.inner
	}

	private mutating func breakLine(_ count: Int, _ indentation: Int) {
		while let last = output.last, last == 0x20 || last == 0x09 { output.removeLast() }
		output += [UInt8](repeating: 0x0A, count: count)
		line = max(indentation, 0)
		for _ in 0..<line { output += unit }
	}

	// MARK: Tokens

	private mutating func copy(_ index: Int, isIndented: Bool = false) {
		let token = tree.tokens[index]
		var text = tree.source[Int(token.start)..<Int(token.end)]
		switch token.kind {
		case .openTag: text = text.prefix(5)
		case .comment, .docComment:
			while let last = text.last, last == 0x20 || last == 0x09 || last == 0x0D { text.removeLast() }
			if isIndented, text.contains(0x0A) { return copyComment(text) }
		default:
			if rules.lowercase.contains(index) { text = Array(tree.text(of: token).lowercased().utf8)[...] }
		}
		output += text
	}

	/// The stars of a comment stay under its first one. Lines without a star are left alone.
	private mutating func copyComment(_ text: ArraySlice<UInt8>) {
		for (n, row) in text.split(separator: 0x0A, omittingEmptySubsequences: false).enumerated() {
			if n > 0 { output.append(0x0A) }
			let content = row.drop { $0 == 0x20 || $0 == 0x09 }
			if n > 0, content.first == UInt8(ascii: "*") {
				for _ in 0..<line { output += unit }
				output.append(0x20)
				output += content
			} else {
				output += row
			}
		}
	}
}
