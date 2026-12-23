/// Moves the selected expression into a constant or a property of the class around it, or into
/// a new parameter of the function around it. A value known without running the code becomes the
/// value of the constant, or the default of the property or parameter. Anything else is assigned
/// before the statement it is taken from, under the rules of `PHPExtractVariable`.
nonisolated public struct PHPIntroduce: Sendable {
	public enum Kind: Sendable { case constant, property, parameter }

	public enum Refusal: Error, Equatable {
		/// The value of a constant depends on running code.
		case notConstant
		case notInClass
		case notInFunction
		/// Interfaces and enums have no properties, those of a readonly class are written once.
		case noProperties
		/// Constants in traits need PHP 8.2, so only a trait that has some gets another.
		case noTraitConstants
		/// A default, attribute or name that must stay as it is written.
		case notReplaceable
		/// A loop would keep the first value.
		case loop
		/// A closure does not see the parameters of the function around it.
		case insideClosure
		case invalidName
		case taken
	}

	public let kind: Kind
	public let suggestedName: String
	/// How many times the class has the same value, for a constant.
	public var occurrences: Int { places.count }
	/// The name of the function that gets the parameter.
	let function: Int?

	/// The selected expression first.
	private let places: [Range<Int>]
	private let text: String
	/// The type written before the name, with a space after it, or empty.
	private let type: String
	/// Where the member is declared. The declaration is `lead`, the member and `trail`.
	private let insertAt: Int
	private let lead: String
	private let trail: String
	/// Before the type or the name of the member.
	private let modifiers: String
	private let isStatic: Bool
	/// Set when the value has to be assigned in the code.
	private let assignment: PHPExtractVariable?
	private let taken: Set<String>

	/// `isTaken` tells about names of the class that this file alone does not show.
	public static func prepare(_ kind: Kind, source: [UInt8], selection: Range<Int>, path: String, index: PHPIndex,
	                           unsaved: @escaping (String) -> [UInt8]? = { _ in nil }) throws -> PHPIntroduce {
		let tree = PHPParser.parse(source)
		let walk = PHPExtractVariable.Walk(tree)
		let range = PHPExtractVariable.trimmed(selection, in: source)
		guard !range.isEmpty, let target = walk.expression(at: range) else { throw PHPExtractVariable.Refusal.noExpression }
		if tree.diagnostics.contains(where: { Int($0.start) <= range.upperBound && Int($0.end) >= range.lowerBound }) {
			throw PHPExtractVariable.Refusal.notExtractable
		}
		let place = Place(target, walk)
		if place.inString { throw PHPExtractVariable.Refusal.inString }
		let isConstant = walk.isConstant(target)
		switch kind {
		case .constant:
			guard isConstant else { throw Refusal.notConstant }
			guard let body = place.classBody else { throw Refusal.notInClass }
			guard walk.isReplaceable(target) else { throw Refusal.notReplaceable }
			return try constant(target, body: body, walk, range, taken: names(.constant, at: range, tree, body, path, index, unsaved))
		case .property:
			guard let body = place.classBody else { throw Refusal.notInClass }
			return try property(target, body: body, place, walk, range, isConstant: isConstant,
			                    taken: names(.property, at: range, tree, body, path, index, unsaved))
		case .parameter:
			return try parameter(target, place, walk, range, isConstant: isConstant)
		}
	}

	/// The changes in the asked file, in file order. For a parameter without the parameter itself.
	/// `everywhere` replaces all occurrences of a constant.
	public func edits(name: String, everywhere: Bool = false) throws -> [(Range<Int>, String)] {
		let bare = try checked(name)
		if kind == .parameter {
			guard let assignment else { return [(places[0], "$" + bare)] }
			return assignment.edits(assigningTo: "$" + bare, with: "??=")
		}
		let use = kind == .constant ? "self::" + bare : (isStatic ? "self::$" : "$this->") + bare
		var member = modifiers + type + (kind == .constant ? "" : "$") + bare
		if assignment == nil { member += " = " + text }
		var result = [(insertAt..<insertAt, lead + member + ";" + trail)]
		if let assignment {
			result += assignment.edits(assigningTo: use, with: "=")
		} else {
			result += (everywhere ? places : [places[0]]).map { ($0, use) }
		}
		return result.sorted { $0.0.lowerBound < $1.0.lowerBound }
	}

	/// The new parameter as written in the list.
	func parameterText(name: String) throws -> String {
		type + "$" + (try checked(name)) + " = " + (assignment == nil ? text : "null")
	}

	private func checked(_ name: String) throws -> String {
		let bare = name.hasPrefix("$") && kind != .constant ? String(name.dropFirst()) : name
		guard PHPExtractVariable.isValid(bare), kind == .constant ? bare.lowercased() != "class" : bare != "this" else {
			throw Refusal.invalidName
		}
		guard !taken.contains(bare) else { throw Refusal.taken }
		return bare
	}

	// MARK: Kinds

	private static func constant(_ target: Int, body: Int, _ walk: PHPExtractVariable.Walk, _ range: Range<Int>,
	                             taken: Set<String>) throws -> PHPIntroduce {
		let tree = walk.tree
		let owner = tree.nodes[walk.parents[body]].kind
		if owner == .traitDeclaration, tree.children(of: body, .classConst).isEmpty { throw Refusal.noTraitConstants }
		let words = walk.words(of: target)
		var others: [Range<Int>] = []
		var stack = tree.children(of: body)
		while let node = stack.popLast() {
			// `self` means another class there, or none.
			if [.anonymousClass, .function].contains(tree.nodes[node].kind) {
				if tree.nodes[node].kind == .anonymousClass { stack += tree.children(of: node, .argumentList) }
				continue
			}
			if node != target, tree.nodes[node].kind == tree.nodes[target].kind, walk.words(of: node) == words, walk.isReplaceable(node),
			   !walk.isNegated(node) {
				others.append(walk.span(node))
			} else {
				stack += tree.children(of: node)
			}
		}
		let place = Self.place(for: .classConst, after: [.traitUse, .enumCase], in: body, walk)
		return PHPIntroduce(
			kind: .constant, suggestedName: free(constantName(of: target, walk), taken, separator: "_"), function: nil,
			places: [range] + others.sorted { $0.lowerBound < $1.lowerBound }, text: tree.text(of: target), type: "",
			insertAt: place.offset, lead: place.lead, trail: place.trail,
			modifiers: owner == .interfaceDeclaration ? "const " : "private const ", isStatic: false, assignment: nil, taken: taken)
	}

	private static func property(_ target: Int, body: Int, _ place: Place, _ walk: PHPExtractVariable.Walk, _ range: Range<Int>,
	                             isConstant: Bool, taken: Set<String>) throws -> PHPIntroduce {
		let tree = walk.tree, owner = walk.parents[body]
		if [.interfaceDeclaration, .enumDeclaration].contains(tree.nodes[owner].kind) || tree.nodes[owner].modifiers.contains(.readonly) {
			throw Refusal.noProperties
		}
		// Only the code of a method can read a property.
		guard place.inCode else { throw Refusal.notReplaceable }
		guard walk.isReplaceable(target) || !isConstant else { throw Refusal.notReplaceable }
		var assignment: PHPExtractVariable?
		if !isConstant || walk.mayNotExist(target, in: place.function ?? 0) {
			assignment = try PHPExtractVariable.prepare(source: tree.source, selection: range)
		}
		let properties = tree.children(of: body, .property)
		// A class without types may have to run on a PHP without them.
		let isTyped = properties.isEmpty || properties.contains { property in
			tree.children(of: property).contains { [.namedType, .nullableType, .unionType, .intersectionType].contains(tree.nodes[$0].kind) }
		}
		let type = isTyped ? walk.valueType(of: target).map { $0 + " " } ?? "" : ""
		let spot = Self.place(for: .property, after: [.traitUse, .enumCase, .classConst], in: body, walk)
		return PHPIntroduce(
			kind: .property, suggestedName: free(walk.suggestion(for: target, avoiding: []), taken), function: nil,
			places: [range], text: tree.text(of: target), type: type, insertAt: spot.offset, lead: spot.lead, trail: spot.trail,
			modifiers: place.isStatic ? "private static " : "private ", isStatic: place.isStatic, assignment: assignment, taken: taken)
	}

	private static func parameter(_ target: Int, _ place: Place, _ walk: PHPExtractVariable.Walk, _ range: Range<Int>,
	                              isConstant: Bool) throws -> PHPIntroduce {
		let tree = walk.tree
		guard let function = place.function, let name = tree.child(function, .name) else { throw Refusal.notInFunction }
		guard place.inCode else { throw Refusal.notReplaceable }
		if place.inClosure { throw Refusal.insideClosure }
		guard walk.isReplaceable(target) || !isConstant else { throw Refusal.notReplaceable }
		var type = walk.valueType(of: target) ?? ""
		var assignment: PHPExtractVariable?
		if !isConstant || walk.mayNotExist(target, in: function) {
			if place.inLoop { throw Refusal.loop }
			assignment = try PHPExtractVariable.prepare(source: tree.source, selection: range)
			if !type.isEmpty { type = "?" + type }
		}
		let taken = walk.variables(in: function)
		return PHPIntroduce(
			kind: .parameter, suggestedName: walk.suggestion(for: target, avoiding: taken), function: walk.span(name).lowerBound,
			places: [range], text: tree.text(of: target), type: type.isEmpty ? "" : type + " ", insertAt: 0, lead: "", trail: "",
			modifiers: "", isStatic: false, assignment: assignment, taken: taken)
	}

	// MARK: Places

	/// What lies around the expression, up to its class.
	private struct Place {
		var classBody: Int?
		/// The nearest function or method with a name.
		var function: Int?
		var isStatic = false
		var inClosure = false
		var inLoop = false
		var inString = false
		/// In a block of a function, not in a default, an attribute or the value of a static variable.
		var inCode = false

		init(_ target: Int, _ walk: PHPExtractVariable.Walk) {
			let nodes = walk.tree.nodes
			var fixed = false
			var at = walk.parents[target]
			while at >= 0 {
				switch nodes[at].kind {
				case .interpolatedString: inString = true
				case .parameterList, .attributeGroup, .staticVariables: fixed = true
				case .closure, .arrowFunction:
					if function == nil {
						inClosure = inClosure || nodes[at].kind == .closure
						isStatic = isStatic || nodes[at].modifiers.contains(.static)
					}
				case .whileStatement, .doWhile, .forStatement, .foreachStatement: inLoop = true
				case .function, .method:
					if function == nil { function = at }
					isStatic = isStatic || nodes[at].modifiers.contains(.static)
				case .propertyHook: inCode = !fixed
				case .classBody:
					classBody = at
					inCode = inCode || function != nil && !fixed
					// `$this` and `self` do not reach into a function declared inside a method.
					if let function, nodes[function].kind == .function { classBody = nil }
					return
				default: break
				}
				at = walk.parents[at]
			}
			inCode = function != nil && !fixed
		}
	}

	/// After the last member of the same kind before the methods, else after those that come first, else at the start.
	private static func place(for kind: PHPNodeKind, after earlier: Set<PHPNodeKind>, in body: Int,
	                          _ walk: PHPExtractVariable.Walk) -> (offset: Int, lead: String, trail: String) {
		let tree = walk.tree, source = tree.source
		let newline = source.contains(13) ? "\r\n" : "\n"
		let members = tree.children(of: body)
		var indent = "\t"
		if let first = members.first {
			let start = walk.span(first).lowerBound
			let line = source[(source[..<start].lastIndex(of: 10).map { $0 + 1 } ?? 0)..<start]
			if !line.isEmpty, line.allSatisfy({ $0 == 32 || $0 == 9 }) { indent = String(decoding: line, as: UTF8.self) }
		}
		let head = members.prefix { tree.nodes[$0].kind != .method }
		let same = head.last { tree.nodes[$0].kind == kind }
		if let anchor = same ?? head.last(where: { earlier.contains(tree.nodes[$0].kind) }) {
			// A comment on the same line belongs to the member before.
			var end = walk.span(anchor).upperBound
			for token in tree.tokens[Int(tree.nodes[anchor].endToken)...] where Int(token.start) >= end {
				let text = source[Int(token.start)..<Int(token.end)]
				guard token.kind == .comment, !text.contains(10) || text.last == 10 else {
					if token.kind == .whitespace, !text.contains(10) { continue }
					break
				}
				end = Int(token.end) - (text.last == 10 ? 1 : 0)
				if end > 0, source[end - 1] == 13 { end -= 1 }
			}
			return (end, newline + (same == nil ? newline : "") + indent, "")
		}
		let open = walk.span(body).lowerBound + 1
		return (open, newline + indent, newline)
	}

	// MARK: Names

	/// The names of the kind that the class, its parents, traits and users already have.
	private static func names(_ kind: Kind, at range: Range<Int>, _ tree: PHPSyntaxTree, _ body: Int, _ path: String, _ index: PHPIndex,
	                          _ unsaved: @escaping (String) -> [UInt8]?) -> Set<String> {
		var finder = PHPDefinition(index: index, path: path, unsaved: unsaved, tree: tree)
		finder.parsed[path] = PHPSymbolCollector.symbols(in: tree)
		guard let first = tree.tokens.firstIndex(where: { $0.start >= range.lowerBound }) else { return [] }
		finder.readScope(before: first)
		finder.locate(first)
		let kinds: Set<PHPSymbol.Kind> = kind == .constant ? [.classConstant, .enumCase] : [.property]
		var names: Set<String> = []
		if let own = finder.enclosingType() {
			names = finder.memberNames(kinds, in: [(path, own)])
			if own.kind == .traitType {
				let users = index.allSymbols().flatMap { file, symbols in
					symbols.filter { $0.traits.contains { $0.lowercased() == own.name.lowercased() } }.map { (path: file, symbol: $0) }
				}
				names.formUnion(finder.memberNames(kinds, in: users))
			}
		}
		// Properties created without a declaration.
		if kind == .property {
			let tokens = tree.tokens[Int(tree.nodes[body].firstToken)..<Int(tree.nodes[body].endToken)].filter { !$0.isTrivia }
			for (access, name) in zip(tokens, tokens.dropFirst()) where access.op == PHPOp.arrow || access.op == PHPOp.nullsafe {
				if name.kind == .ident { names.insert(tree.text(of: name)) }
			}
		}
		return names
	}

	private static func free(_ base: String, _ taken: Set<String>, separator: String = "") -> String {
		guard taken.contains(base) else { return base }
		var n = 2
		while taken.contains(base + separator + "\(n)") { n += 1 }
		return base + separator + "\(n)"
	}

	private static func constantName(of target: Int, _ walk: PHPExtractVariable.Walk) -> String {
		let tree = walk.tree, text = tree.text(of: target)
		switch tree.nodes[target].kind {
		case .literal where text.first == "'" || text.first == "\"":
			let words = text.dropFirst().dropLast().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
			let name = words.map { upperSnake(String($0)) }.joined(separator: "_")
			return name.count <= 40 && name.first?.isLetter == true ? name : "TEXT"
		case .classConstFetch:
			let name = text.split { $0 == ":" || $0 == "\\" }.suffix(text.lowercased().hasSuffix("::class") ? 2 : 1).map { upperSnake(String($0)) }
			return name.joined(separator: "_")
		default:
			return upperSnake(walk.suggestion(for: target, avoiding: []))
		}
	}

	private static func upperSnake(_ word: String) -> String {
		var result = ""
		var previous: Character?
		for character in word {
			if character.isUppercase, previous?.isLowercase == true || previous?.isNumber == true { result += "_" }
			result += character.uppercased()
			previous = character
		}
		return result
	}
}

// MARK: Values

nonisolated extension PHPExtractVariable.Walk {
	/// Whether PHP accepts the expression as the value of a constant, whatever its place.
	func isConstant(_ index: Int) -> Bool {
		let children = tree.children(of: index)
		switch tree.nodes[index].kind {
		case .literal: return true
		case .name:
			return !["__line__", "__function__", "__method__", "__class__", "__trait__", "__property__"].contains(tree.text(of: index).lowercased())
		case .parenthesized, .arrayLiteral, .arrayElement, .binary, .ternary, .arrayAccess:
			let words = words(of: index)
			if words.contains("instanceof") || words.contains("|>") || children.isEmpty && tree.nodes[index].kind != .arrayLiteral { return false }
			// `$list[]` has nothing in its brackets, but it starts with a variable anyway.
			return children.allSatisfy(isConstant)
		case .unary:
			return ["-", "+", "!", "~"].contains(words(of: index).first) && children.allSatisfy(isConstant)
		case .classConstFetch:
			guard let owner = children.first, tree.nodes[owner].kind == .name, tree.text(of: owner).lowercased() != "static" else { return false }
			return !words(of: index).contains("{")
		default: return false
		}
	}

	/// Whether a constant or variable may stand in place of the constant expression.
	func isReplaceable(_ index: Int) -> Bool {
		let parent = parents[index]
		guard parent >= 0 else { return false }
		let isFirst = tree.children(of: parent).first == index
		switch tree.nodes[parent].kind {
		case .breakStatement, .continueStatement, .declare, .traitAdaptation: return false
		// `self::NAME()` would call a method.
		case .call, .staticCall, .classConstFetch, .staticPropertyFetch, .newExpression: return !isFirst
		default: break
		}
		var at = parent
		while at >= 0, tree.nodes[at].kind != .classBody {
			if tree.nodes[at].kind == .interpolatedString { return false }
			at = parents[at]
		}
		return true
	}

	func isNegated(_ index: Int) -> Bool {
		parents[index] >= 0 && tree.nodes[parents[index]].kind == .unary && ["-", "+"].contains(words(of: parents[index]).first)
	}

	/// Whether the value names something the function first asks about, so it must not be read earlier.
	func mayNotExist(_ index: Int, in function: Int) -> Bool {
		let node = tree.nodes[index]
		let names = tree.tokens[Int(node.firstToken)..<Int(node.endToken)].contains {
			($0.kind == .ident || $0.kind == .name) && !["true", "false", "null", "array", "self"].contains(tree.text(of: $0).lowercased())
		}
		guard names else { return false }
		let asks: Set<String> = ["defined", "class_exists", "interface_exists", "enum_exists", "extension_loaded", "function_exists"]
		return words(of: function).contains { asks.contains($0.lowercased()) }
	}

	/// The tokens without spaces and comments.
	func words(of index: Int) -> [String] {
		let node = tree.nodes[index]
		return tree.tokens[Int(node.firstToken)..<Int(node.endToken)].filter { !$0.isTrivia }.map(tree.text(of:))
	}

	/// The type of a value that shows it, nil when it takes more than a look.
	func valueType(of index: Int) -> String? {
		let children = tree.children(of: index), text = tree.text(of: index)
		switch tree.nodes[index].kind {
		case .arrayLiteral: return "array"
		case .interpolatedString: return "string"
		case .literal:
			guard text.first?.isNumber == true || text.first == "." else { return "string" }
			let digits = text.replacing("_", with: "").lowercased()
			if digits.hasPrefix("0x") || digits.hasPrefix("0b") || digits.hasPrefix("0o") { return digits.count < 18 ? "int" : nil }
			if digits.contains(where: { $0 == "." || $0 == "e" }) { return "float" }
			return Int(digits) == nil ? nil : "int"
		case .parenthesized: return children.first.flatMap(valueType)
		case .unary where ["-", "+"].contains(words(of: index).first):
			return children.first.flatMap(valueType).flatMap { ["int", "float"].contains($0) ? $0 : nil }
		case .unary where words(of: index).first == "!": return "bool"
		case .classConstFetch where text.lowercased().hasSuffix("::class"): return "string"
		case .newExpression:
			guard let name = children.first, tree.nodes[name].kind == .name, tree.text(of: name).lowercased() != "static" else { return nil }
			return tree.text(of: name)
		default: return nil
		}
	}
}

// MARK: Parameter

nonisolated extension PHPIntroduce {
	/// The changes of all files for a new parameter: `change` is the signature of its function.
	/// The calls stay, because the parameter has a default.
	func edits(name: String, with change: PHPChangeSignature) throws -> PHPChangeSignature.Plan {
		let own = try edits(name: name).map {
			PHPChangeSignature.Edit(range: Int32($0.0.lowerBound)..<Int32($0.0.upperBound), text: $0.1)
		}
		let list = (change.parameters.map(\.text) + [try parameterText(name: name)]).joined(separator: ", ")
		let plan = try change.plan(to: list)
		var edits = plan.edits
		// A call inside the expression or around it that changes too would have to be merged with it.
		guard !edits[change.path, default: []].contains(where: { edit in own.contains { $0.range.overlaps(edit.range) } }) else {
			throw Refusal.notReplaceable
		}
		edits[change.path, default: []] += own
		return PHPChangeSignature.Plan(edits: edits, replaced: plan.replaced.union([text.lowercased(), ""]), reordersProperties: false)
	}
}
