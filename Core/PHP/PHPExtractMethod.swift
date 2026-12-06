/// Moves the selected statements into a new method (or function) and calls it. Variables the
/// statements read become parameters, variables they change that the code around still uses are
/// returned. Anything a new method could not reproduce is refused.
nonisolated public struct PHPExtractMethod: Sendable {
	public enum Refusal: Error, Equatable {
		/// The selection is not one or more complete statements of a block.
		case noStatements
		/// Not inside a method or function.
		case notInFunction
		/// Inside a closure or arrow function.
		case insideClosure
		/// `return` that is not the last statement, `break`, `continue`, `yield` or `goto` leaving the selection.
		case controlFlow
		/// `global`, `static`, `unset`, `compact`, `extract`, `include`, variable variables.
		case scopeAccess
		/// A variable changed by reference.
		case reference
		/// Declarations, syntax errors.
		case notExtractable
		case invalidName
		case taken
	}

	public let suggestedName: String

	private let replaced: Range<Int>
	private let insertAt: Int
	private let parameters: [String]
	private let returned: [String]
	private let tailReturn: Bool
	private let isMethod: Bool
	private let isStatic: Bool
	private let taken: Set<String>
	private let body: String
	private let indent: String
	private let unit: String
	private let newline: String
	private let braceOnNewLine: Bool

	/// `index` tells which functions in other files take parameters by reference.
	public static func prepare(source: [UInt8], selection: Range<Int>, index: PHPIndex? = nil) throws -> PHPExtractMethod {
		var from = selection.lowerBound, to = selection.upperBound
		guard from >= 0, to <= source.count, from < to else { throw Refusal.noStatements }
		while from < to, isSpace(source[from]) { from += 1 }
		while to > from, isSpace(source[to - 1]) { to -= 1 }
		guard from < to else { throw Refusal.noStatements }
		let tree = PHPParser.parse(source)
		let walk = PHPExtractVariable.Walk(tree)

		// The deepest block with whole statements exactly covering the selection.
		var best: (block: Int, statements: [Int])?
		for index in tree.nodes.indices where tree.nodes[index].kind == .block {
			let kids = tree.children(of: index)
			guard let first = kids.firstIndex(where: { walk.span($0).lowerBound == from }),
			      let last = kids.firstIndex(where: { walk.span($0).upperBound == to }), first <= last else { continue }
			if best.map({ walk.depth(index) > walk.depth($0.block) }) ?? true { best = (index, Array(kids[first...last])) }
		}
		guard let (block, statements) = best else { throw Refusal.noStatements }

		var owner = walk.parents[block]
		var loop: Int?
		while owner >= 0 {
			switch tree.nodes[owner].kind {
			case .function, .method: break
			case .closure, .arrowFunction: throw Refusal.insideClosure
			case .whileStatement, .doWhile, .forStatement, .foreachStatement: loop = owner; owner = walk.parents[owner]; continue
			default: owner = walk.parents[owner]; continue
			}
			break
		}
		guard owner >= 0 else { throw Refusal.notInFunction }
		let around = walk.span(owner)
		if tree.diagnostics.contains(where: { Int($0.start) <= around.upperBound && Int($0.end) >= around.lowerBound }) {
			throw Refusal.notExtractable
		}

		var references: [String: Set<Int>] = [:]
		if let index {
			var called = Set<String>()
			for at in Int(tree.nodes[statements[0]].firstToken)..<Int(tree.nodes[statements[statements.count - 1]].endToken)
			where tree.tokens[at].kind == .ident || tree.tokens[at].kind == .name {
				var next = at + 1
				while next < tree.tokens.count, tree.tokens[next].isTrivia { next += 1 }
				guard next < tree.tokens.count, tree.tokens[next].kind == .op, tree.text(of: tree.tokens[next]) == "(" else { continue }
				called.insert(shortName(tree.text(of: tree.tokens[at])))
			}
			references = index.referenceParameters(named: called)
		}
		for index in tree.nodes.indices where [.function, .method].contains(tree.nodes[index].kind) {
			guard let list = tree.child(index, .parameterList) else { continue }
			for (position, parameter) in tree.children(of: list, .parameter).enumerated()
			where tree.nodes[parameter].modifiers.contains(.byReference) {
				references[methodName(index, tree).lowercased(), default: []].insert(position)
			}
		}
		var scan = Scan(tree: tree, walk: walk, block: block, references: references)
		for statement in statements { try scan.visit(statement) }
		// The only `return` allowed ends the selection and returns a value.
		let tail = tree.nodes[statements[statements.count - 1]].kind == .returnStatement
			&& !tree.children(of: statements[statements.count - 1]).isEmpty
		guard scan.returns == (tail ? 1 : 0) else { throw Refusal.controlFlow }

		let firstToken = Int(tree.nodes[statements[0]].firstToken)
		let endToken = Int(tree.nodes[statements[statements.count - 1]].endToken)
		var before = scan.names(tokens: Int(tree.nodes[owner].firstToken)..<firstToken)
		var after = scan.names(tokens: endToken..<Int(tree.nodes[owner].endToken))
		if let loop {
			// A later pass of the loop sees what the selection wrote and what comes after it.
			before.formUnion(scan.names(tokens: endToken..<Int(tree.nodes[loop].endToken)))
			after.formUnion(scan.names(tokens: Int(tree.nodes[loop].firstToken)..<firstToken))
		}
		var byReference = Set<String>()
		if let list = tree.child(owner, .parameterList) {
			for parameter in tree.children(of: list, .parameter) where tree.nodes[parameter].modifiers.contains(.byReference) {
				if let variable = tree.child(parameter, .variable) { byReference.insert(String(tree.text(of: variable).dropFirst())) }
			}
		}

		var parameters: [String] = [], returned: [String] = []
		for (name, use) in scan.uses.sorted(by: { $0.value.order < $1.value.order }) {
			if byReference.contains(name), use.written { throw Refusal.reference }
			let needsOld = use.readsOld || (use.conditional && !use.definite)
			if needsOld, before.contains(name) || !use.written { parameters.append(name) }
			if use.written, !tail, after.contains(name) { returned.append(name) }
		}

		let isMethod = tree.nodes[owner].kind == .method
		var taken = Set<String>()
		if isMethod, walk.parents[owner] >= 0 {
			for member in tree.children(of: walk.parents[owner], .method) { taken.insert(methodName(member, tree).lowercased()) }
		} else {
			for index in tree.nodes.indices where tree.nodes[index].kind == .function { taken.insert(methodName(index, tree).lowercased()) }
		}
		var name = "extracted", n = 2
		while taken.contains(name) { name = "extracted\(n)"; n += 1 }

		// Layout.
		func lineIndent(at offset: Int) -> String {
			var start = offset
			while start > 0, source[start - 1] != 10 { start -= 1 }
			var end = start
			while end < source.count, source[end] == 32 || source[end] == 9 { end += 1 }
			return String(decoding: source[start..<end], as: UTF8.self)
		}
		let ownerSpan = walk.span(owner)
		let indent = lineIndent(at: ownerSpan.lowerBound)
		let selectionIndent = lineIndent(at: from)
		let inner = lineIndent(at: walk.span(tree.children(of: tree.child(owner, .block) ?? block).first ?? statements[0]).lowerBound)
		let unit = inner.hasPrefix("\t") ? "\t" : (inner.count > indent.count ? String(repeating: " ", count: inner.count - indent.count) : "    ")
		let newline = source.contains(13) ? "\r\n" : "\n"
		var bodyLines: [String] = []
		let text = String(decoding: source[from..<to], as: UTF8.self)
		for (offset, line) in text.components(separatedBy: newline).enumerated() {
			var line = Substring(line)
			if offset > 0, line.hasPrefix(selectionIndent) { line = line.dropFirst(selectionIndent.count) }
			bodyLines.append(line.isEmpty || line.allSatisfy({ $0 == " " || $0 == "\t" }) ? "" : indent + unit + line)
		}
		let bodyBlock = tree.child(owner, .block) ?? block
		let braceStart = Int(tree.nodes[bodyBlock].firstToken)
		var previous = braceStart - 1
		while previous >= 0, tree.tokens[previous].isTrivia { previous -= 1 }
		let gap = previous >= 0 ? source[Int(tree.tokens[previous].end)..<Int(tree.tokens[braceStart].start)] : []

		return PHPExtractMethod(
			suggestedName: name, replaced: from..<to, insertAt: ownerSpan.upperBound, parameters: parameters, returned: returned,
			tailReturn: tail, isMethod: isMethod, isStatic: tree.nodes[owner].modifiers.contains(.static), taken: taken,
			body: bodyLines.joined(separator: newline), indent: indent, unit: unit, newline: newline,
			braceOnNewLine: gap.contains(10))
	}

	/// The edits in file order. `name` is a bare identifier.
	public func edits(name: String) throws -> [(Range<Int>, String)] {
		guard PHPExtractVariable.isValid(name) else { throw Refusal.invalidName }
		guard !taken.contains(name.lowercased()) else { throw Refusal.taken }
		let arguments = parameters.map { "$" + $0 }.joined(separator: ", ")
		let callee = isMethod ? (isStatic ? "self::" : "$this->") + name : name
		let call = "\(callee)(\(arguments))"
		let statement: String
		if tailReturn {
			statement = "return \(call);"
		} else if returned.isEmpty {
			statement = "\(call);"
		} else if returned.count == 1 {
			statement = "$\(returned[0]) = \(call);"
		} else {
			statement = "[\(returned.map { "$" + $0 }.joined(separator: ", "))] = \(call);"
		}
		let head = (isMethod ? "private " + (isStatic ? "static " : "") : "") + "function \(name)(\(arguments))"
		var lines = [indent + head + (braceOnNewLine ? newline + indent + "{" : " {"), body]
		if !returned.isEmpty, !tailReturn {
			let value = returned.count == 1 ? "$\(returned[0])" : "[\(returned.map { "$" + $0 }.joined(separator: ", "))]"
			lines.append(indent + unit + "return \(value);")
		}
		lines.append(indent + "}")
		let declaration = newline + newline + lines.joined(separator: newline)
		return [(replaced, statement), (insertAt..<insertAt, declaration)]
	}

	private static func isSpace(_ byte: UInt8) -> Bool { byte == 32 || byte == 9 || byte == 10 || byte == 13 }

	private static func shortName(_ name: String) -> String {
		name.lowercased().split(separator: "\\").last.map(String.init) ?? name.lowercased()
	}

	private static func methodName(_ index: Int, _ tree: PHPSyntaxTree) -> String {
		tree.child(index, .name).map { tree.text(of: $0) } ?? ""
	}

	// MARK: Variables

	private struct Use {
		var order: Int
		/// The old value is read before any unconditional plain assignment.
		var readsOld = false
		var written = false
		/// Written somewhere that may not run, or by `+=`, `++`, an element assignment.
		var conditional = false
		/// A plain assignment that always runs.
		var definite = false
	}

	private struct Scan {
		let tree: PHPSyntaxTree
		let walk: PHPExtractVariable.Walk
		let block: Int
		/// Names of functions and methods declared in the file with the positions of their `&` parameters.
		let references: [String: Set<Int>]
		var uses: [String: Use] = [:]
		var returns = 0

		static let ignored: Set<String> = [
			"this", "GLOBALS", "_GET", "_POST", "_COOKIE", "_FILES", "_SERVER", "_ENV", "_REQUEST", "_SESSION",
		]
		static let scopeFunctions: Set<String> = [
			"compact", "extract", "get_defined_vars", "eval", "func_get_args", "func_get_arg", "func_num_args", "parse_str_scope",
		]
		/// Built-ins that change a plain variable passed to them.
		static let byReferenceFunctions: Set<String> = [
			"sort", "rsort", "usort", "uasort", "uksort", "ksort", "krsort", "asort", "arsort", "natsort", "natcasesort",
			"shuffle", "array_multisort", "array_push", "array_pop", "array_shift", "array_unshift", "array_splice",
			"array_walk", "array_walk_recursive", "reset", "end", "next", "prev", "each", "preg_match", "preg_match_all",
			"preg_replace_callback", "preg_replace", "str_replace", "str_ireplace", "settype", "parse_str", "sscanf",
			"exec", "similar_text", "fscanf", "getimagesize", "openssl_sign", "openssl_encrypt", "list_scope",
		]

		func name(_ index: Int) -> String { String(tree.text(of: index).dropFirst()) }

		/// Variable names mentioned in the tokens, also inside strings.
		func names(tokens range: Range<Int>) -> Set<String> {
			var result = Set<String>()
			for token in tree.tokens[range] where token.kind != .comment && token.kind != .docComment {
				var at = Int(token.start)
				let end = Int(token.end)
				while at < end {
					defer { at += 1 }
					guard tree.source[at] == UInt8(ascii: "$"), at + 1 < end else { continue }
					var stop = at + 1
					while stop < end, Self.isIdentifier(tree.source[stop]) { stop += 1 }
					if stop > at + 1 { result.insert(String(decoding: tree.source[(at + 1)..<stop], as: UTF8.self)) }
				}
			}
			return result
		}

		private static func isIdentifier(_ byte: UInt8) -> Bool {
			byte == 95 || byte >= 0x80 || (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
		}

		mutating func touch(_ name: String) -> Bool {
			guard !Self.ignored.contains(name) else { return false }
			if uses[name] == nil { uses[name] = Use(order: uses.count) }
			return true
		}

		mutating func read(_ name: String) {
			guard touch(name), var use = uses[name] else { return }
			if !use.definite { use.readsOld = true }
			uses[name] = use
		}

		mutating func write(_ name: String, compound: Bool, definite: Bool) {
			guard touch(name), var use = uses[name] else { return }
			if compound, !use.definite { use.readsOld = true }
			use.written = true
			if definite, !compound { use.definite = true } else { use.conditional = true }
			uses[name] = use
		}

		private func nextToken(after index: Int) -> PHPToken? {
			var at = Int(tree.nodes[index].endToken)
			while tree.tokens.indices.contains(at), tree.tokens[at].isTrivia { at += 1 }
			return tree.tokens.indices.contains(at) ? tree.tokens[at] : nil
		}

		/// `&$x` in `= &$x`, `as &$x`, `[&$x]`.
		private func isReference(_ variable: Int) -> Bool {
			var at = Int(tree.nodes[variable].firstToken) - 1
			while at >= 0, tree.tokens[at].isTrivia { at -= 1 }
			guard at >= 0, tree.tokens[at].kind == .op, tree.text(of: tree.tokens[at]) == "&" else { return false }
			at -= 1
			while at >= 0, tree.tokens[at].isTrivia { at -= 1 }
			guard at >= 0 else { return false }
			let token = tree.tokens[at], text = tree.text(of: token)
			if token.kind == .op { return ![")", "]", "}"].contains(text) }
			return text.lowercased() == "as"
		}

		mutating func visit(_ index: Int) throws {
			let node = tree.nodes[index]
			switch node.kind {
			case .variable:
				if isReference(index) { throw Refusal.reference }
				read(name(index))
			case .dynamicVariable, .global, .staticVariables, .unset: throw Refusal.scopeAccess
			case .function, .classDeclaration, .interfaceDeclaration, .traitDeclaration, .enumDeclaration, .anonymousClass,
			     .namespace, .useDeclaration, .constDeclaration, .declare, .haltCompiler, .inlineHTML, .error:
				throw Refusal.notExtractable
			case .yieldExpression, .goto, .label: throw Refusal.controlFlow
			case .returnStatement:
				returns += 1
				for child in tree.children(of: index) { try visit(child) }
			case .breakStatement, .continueStatement:
				var at = walk.parents[index]
				var inside = false
				while at >= 0, at != block {
					if [.whileStatement, .doWhile, .forStatement, .foreachStatement, .switchStatement].contains(tree.nodes[at].kind) { inside = true; break }
					at = walk.parents[at]
				}
				let words = tree.text(of: index).split(whereSeparator: { " \t\r\n;".contains($0) })
				if !inside || (words.count > 1 && Int(words[1]).map({ $0 > 1 }) ?? true) { throw Refusal.controlFlow }
			case .closure:
				for use in tree.children(of: index, .closureUse) {
					for variable in tree.children(of: use) {
						if isReference(variable) { throw Refusal.reference }
						if tree.nodes[variable].kind == .variable { read(name(variable)) }
					}
					if tree.text(of: use).contains("&") { throw Refusal.reference }
				}
			case .arrowFunction:
				var own = Set<String>()
				if let list = tree.child(index, .parameterList) { own = names(tokens: Int(tree.nodes[list].firstToken)..<Int(tree.nodes[list].endToken)) }
				for variable in names(tokens: Int(node.firstToken)..<Int(node.endToken)).subtracting(own) { read(variable) }
			case .interpolatedString:
				for variable in names(tokens: Int(node.firstToken)..<Int(node.endToken)) { read(variable) }
				for child in tree.children(of: index) { try visit(child) }
			case .assignment:
				let kids = tree.children(of: index)
				guard kids.count == 2, let op = nextToken(after: kids[0]) else { throw Refusal.notExtractable }
				var at = Int(op.end)
				while at < tree.source.count, tree.source[at] == 32 || tree.source[at] == 9 { at += 1 }
				if tree.source[at] == UInt8(ascii: "&") { throw Refusal.reference }
				try visit(kids[1])
				let statement = walk.parents[index]
				let definite = tree.nodes[statement].kind == .expressionStatement && walk.parents[statement] == block
				try target(kids[0], compound: tree.text(of: op) != "=", definite: definite)
			case .postfix, .unary:
				let text = tree.text(of: index)
				let word = text.split(whereSeparator: { " \t\r\n($".contains($0) }).first.map { $0.lowercased() } ?? ""
				if ["include", "include_once", "require", "require_once", "eval"].contains(word) { throw Refusal.scopeAccess }
				if let operand = tree.children(of: index).first, text.hasPrefix("++") || text.hasPrefix("--") || text.hasSuffix("++") || text.hasSuffix("--") {
					try target(operand, compound: true, definite: false)
				} else {
					for child in tree.children(of: index) { try visit(child) }
				}
			case .foreachStatement:
				let kids = tree.children(of: index)
				guard kids.count >= 3 else { throw Refusal.notExtractable }
				try visit(kids[0])
				let hasKey = nextToken(after: kids[1]).map { tree.text(of: $0) == "=>" } ?? false
				let targets = hasKey ? 2 : 1
				for kid in kids[1...targets] { try target(kid, compound: false, definite: false) }
				for kid in kids[(targets + 1)...] { try visit(kid) }
			case .catchClause:
				for kid in tree.children(of: index) {
					if tree.nodes[kid].kind == .variable { write(name(kid), compound: false, definite: false) } else { try visit(kid) }
				}
			case .call, .methodCall, .staticCall:
				let kids = tree.children(of: index)
				var callee = ""
				if node.kind == .call {
					callee = kids.first.map { PHPExtractMethod.shortName(tree.text(of: $0)) } ?? ""
					if Self.scopeFunctions.contains(callee) { throw Refusal.scopeAccess }
				} else if let list = kids.first(where: { tree.nodes[$0].kind == .argumentList }) {
					var at = Int(tree.nodes[list].firstToken) - 1
					while at >= 0, tree.tokens[at].isTrivia { at -= 1 }
					if at >= 0 { callee = PHPExtractMethod.shortName(tree.text(of: tree.tokens[at])) }
				}
				let everything = node.kind == .call && Self.byReferenceFunctions.contains(callee)
				let positions = references[callee] ?? []
				for kid in kids {
					if tree.nodes[kid].kind == .argumentList {
						for (position, argument) in tree.children(of: kid).enumerated()
						where tree.nodes[argument].kind == .variable && (everything || positions.contains(position)) {
							write(name(argument), compound: true, definite: false)
						}
					}
					try visit(kid)
				}
			default:
				for child in tree.children(of: index) { try visit(child) }
			}
		}

		/// The left side of an assignment, `++` or a `foreach` target.
		mutating func target(_ index: Int, compound: Bool, definite: Bool) throws {
			switch tree.nodes[index].kind {
			case .variable:
				if isReference(index) { throw Refusal.reference }
				write(name(index), compound: compound, definite: definite)
			case .arrayAccess:
				let kids = tree.children(of: index)
				for kid in kids.dropFirst() { try visit(kid) }
				if let base = kids.first { try target(base, compound: true, definite: false) }
			case .listExpression, .arrayLiteral:
				for element in tree.children(of: index) {
					let kids = tree.children(of: element)
					if tree.nodes[element].kind != .arrayElement { try target(element, compound: compound, definite: false); continue }
					for kid in kids.dropLast() { try visit(kid) }
					if let last = kids.last { try target(last, compound: compound, definite: false) }
				}
			default:
				try visit(index)
			}
		}
	}
}
