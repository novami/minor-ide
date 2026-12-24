import Foundation


/// Members, arguments and unused code of a file, checked where nothing is left to a guess: a class
/// counts only when it is known for sure with everything it inherits, and code that could reach a
/// member or a variable by its name in a string is left alone.
nonisolated struct PHPMemberInspector {
	private static let functions: Set<PHPNodeKind> = [.function, .method, .closure, .arrowFunction]
	private static let types: Set<PHPNodeKind> = [.classDeclaration, .interfaceDeclaration, .traitDeclaration, .enumDeclaration, .anonymousClass]
	/// Words of code that asks what an object is, or what it has.
	private static let checks: Set<String> = [
		"get_class", "get_debug_type", "instanceof", "is_a", "is_callable", "is_subclass_of", "method_exists", "property_exists",
	]
	/// Code that reads variables by their names.
	private static let variableReaders: Set<String> = [
		"compact", "eval", "extract", "get_defined_vars", "include", "include_once", "parse_str", "require", "require_once",
	]
	/// Classes that take any property.
	private static let open: Set<String> = ["__php_incomplete_class", "simplexmlelement", "stdclass"]

	/// A class with all it inherits.
	private struct Known {
		var methods: Set<String> = []
		var properties: Set<String> = []
		var isInterface = false
		var takesMethods = false
		var takesProperties = false
		/// `Nette\SmartObject` calls handlers of its events and nothing else.
		var hasEvents = false
	}

	private var finder: PHPDefinition
	private let tree: PHPSyntaxTree
	private var known: [String: Known?] = [:]
	private var found: [PHPInspection] = []
	/// The words of each function, lowercase.
	private var words: [Int: Set<String>] = [:]
	/// What the outermost function around gives values to, and the names before `::class` in it.
	private var assigned: (function: Int, targets: Set<String>, asked: Set<String>)?
	private var rebindsClosures = false
	/// The classes of expressions by node, the links of a chain are asked for again and again.
	private var typed: [Int: [String]?] = [:]
	/// Members already looked up, a file asks for the same ones many times.
	private var members: [String: [PHPIndex.Declaration]] = [:]

	static func problems(in tree: PHPSyntaxTree, path: String, index: PHPIndex, unknownNames: Bool) -> [PHPInspection] {
		var inspector = PHPMemberInspector(tree: tree, path: path, index: index)
		inspector.walk(unknownNames: unknownNames)
		return inspector.found
	}

	init(tree: PHPSyntaxTree, path: String, index: PHPIndex) {
		finder = PHPDefinition(index: index, path: path, unsaved: { _ in nil }, tree: tree)
		finder.parsed[path] = PHPSymbolCollector.symbols(in: tree)
		self.tree = tree
		rebindsClosures = tree.tokens.contains { $0.kind == .ident && ["bind", "bindto"].contains(tree.text(of: $0).lowercased()) }
	}

	private mutating func walk(unknownNames: Bool) {
		visit { inspector, node in
			let kind = inspector.tree.nodes[node].kind
			if unknownNames {
				switch kind {
				case .methodCall, .staticCall, .propertyFetch, .staticPropertyFetch: inspector.checkMember(node)
				default: break
				}
				if [.call, .newExpression, .methodCall, .staticCall].contains(kind) { inspector.checkArguments(node) }
			}
			if [.function, .method, .closure].contains(kind) { inspector.checkVariables(node) }
			if kind == .classDeclaration || kind == .enumDeclaration { inspector.checkPrivate(node) }
		}
	}

	/// Visits nodes in document order without recursion.
	mutating func visit(_ body: (inout Self, Int) -> Void) {
		var stack = [(node: 0, depth: 0)]
		while let (node, depth) = stack.popLast() {
			finder.chain.removeSubrange(min(depth, finder.chain.count)...)
			finder.chain.append(node)
			finder.scope.apply(node, of: tree)
			body(&self, node)
			stack += tree.children(of: node).reversed().map { ($0, depth + 1) }
		}
	}

	// MARK: Members

	private mutating func checkMember(_ node: Int) {
		let children = tree.children(of: node), kind = tree.nodes[node].kind
		guard children.count > 1 else { return }
		let isMethod = kind == .methodCall || kind == .staticCall
		guard tree.nodes[children[1]].kind == (kind == .staticPropertyFetch ? .variable : .name) else { return }
		if !isMethod, isAskedFor(node) { return }
		let written = tree.text(of: children[1])
		let name = kind == .staticPropertyFetch ? String(written.dropFirst()) : written
		guard let classes = kind == .methodCall || kind == .propertyFetch ? classes(of: children[0]) : named(children[0]) else { return }
		var all: [Known] = []
		for one in classes {
			// What stands behind an interface often has more, as the template of a presenter does.
			guard let known = hierarchy(of: one), !known.isInterface else { return }
			all.append(known)
		}
		guard !all.isEmpty, !all.contains(where: { has(name, isMethod: isMethod, $0) }) else { return }
		found.append(PHPInspection(kind: isMethod ? .unknownMethod : .unknownProperty,
		                           name: PHPDefinition.short(classes[0]) + "::" + (isMethod ? name + "()" : "$" + name), range: bytes(children[1])))
	}

	private func has(_ name: String, isMethod: Bool, _ known: Known) -> Bool {
		if isMethod {
			return known.takesMethods || known.methods.contains(name.lowercased()) || known.hasEvents && name.hasPrefix("on")
		}
		// A method read as a property is a closure of it with `Nette\SmartObject`.
		return known.takesProperties || known.properties.contains(name) || known.hasEvents && known.methods.contains(name.lowercased())
	}

	/// Whether the property may be missing: `isset($a->b)`, `$a->b ?? null`.
	private func isAskedFor(_ node: Int) -> Bool {
		for at in finder.chain.indices.dropLast().reversed() {
			let parent = finder.chain[at], child = finder.chain[at + 1]
			switch tree.nodes[parent].kind {
			case .unset: return true
			case .call:
				let callee = tree.children(of: parent).first.map { tree.text(of: $0).lowercased() } ?? ""
				return ["isset", "empty"].contains(callee)
			case .binary:
				if tree.children(of: parent).first == child, word(after: child) == "??" { return true }
				return false
			case .assignment: return word(after: child) == "??="
			case .propertyFetch, .arrayAccess, .argumentList, .argument, .parenthesized: continue
			default: return false
			}
		}
		return false
	}

	/// The class with all it inherits, nil when a part of it is not known.
	private mutating func hierarchy(of name: String) -> Known? {
		let key = name.lowercased()
		if let answer = known[key] { return answer }
		// Against a class that inherits itself.
		known[key] = .some(nil)
		let declared = finder.lookup([name])
		guard !declared.isEmpty, !name.isEmpty else { return nil }
		var result = Known()
		if Self.open.contains(key) { result.takesProperties = true }
		if key == "nette\\smartobject" {
			result.hasEvents = true
			known[key] = result
			return result
		}
		for (_, symbol) in declared {
			if symbol.kind == .enumType {
				result.methods.formUnion(["cases", "from", "tryfrom"])
				result.properties.formUnion(["name", "value"])
			}
			if symbol.kind == .interfaceType { result.isInterface = true }
			if symbol.modifiers.contains(.dynamicProperties) { result.takesProperties = true }
			for member in symbol.members {
				switch member.kind {
				case .method:
					let method = member.name.lowercased()
					result.methods.insert(method)
					if method == "__call" || method == "__callstatic" { result.takesMethods = true }
					if method == "__get" || method == "__set" { result.takesProperties = true }
				case .property: result.properties.insert(member.name)
				default: break
				}
			}
			for parent in symbol.extends + symbol.implements + symbol.traits {
				guard let inherited = hierarchy(of: parent) else {
					known[key] = .some(nil)
					return nil
				}
				result.methods.formUnion(inherited.methods)
				result.properties.formUnion(inherited.properties)
				result.takesMethods = result.takesMethods || inherited.takesMethods
				result.takesProperties = result.takesProperties || inherited.takesProperties
				result.hasEvents = result.hasEvents || inherited.hasEvents
			}
		}
		known[key] = result
		return result
	}

	private mutating func member(_ name: String, _ kind: PHPSymbol.Kind, of classes: [String]) -> [PHPIndex.Declaration] {
		let key = "\(kind) \(classes.joined(separator: "|"))::\(name)"
		if let found = members[key] { return found }
		let found = finder.search(name, [kind], in: finder.lookup(classes))
		members[key] = found
		return found
	}

	// MARK: Classes of expressions

	/// `Name`, `self`, `static` or `parent` before `::`.
	private mutating func named(_ node: Int) -> [String]? {
		guard tree.nodes[node].kind == .name else { return classes(of: node) }
		let text = tree.text(of: node)
		if ["self", "static", "parent"].contains(text.lowercased()) { return own().flatMap { text.lowercased() == "parent" ? $0.extends : [$0.name] } }
		return [finder.scope.resolveClass(text)]
	}

	/// The class around, nil in a trait or a nameless class, whose members are elsewhere too.
	private func own() -> PHPSymbol? {
		guard let type = finder.enclosingType(), !type.name.isEmpty, type.kind != .traitType else { return nil }
		if rebindsClosures, finder.chain.contains(where: { tree.nodes[$0].kind == .closure }) { return nil }
		return type
	}

	/// The only classes the expression can be, nil when it is not sure.
	private mutating func classes(of node: Int, depth: Int = 0) -> [String]? {
		if let known = typed[node] { return known }
		let result = findClasses(of: node, depth: depth)
		typed[node] = .some(result)
		return result
	}

	private mutating func findClasses(of node: Int, depth: Int) -> [String]? {
		guard depth < 12 else { return nil }
		let children = tree.children(of: node), text = tree.text(of: node)
		switch tree.nodes[node].kind {
		case .parenthesized, .cloneExpression:
			return children.first.flatMap { classes(of: $0, depth: depth + 1) }
		case .newExpression:
			return tree.child(node, .name).flatMap { named($0) }
		case .variable:
			if text == "$this" {
				guard !asks(for: text, ["method_exists", "property_exists", "is_callable", "instanceof"]) else { return nil }
				return own().map { [$0.name] }
			}
			return asks(for: text) ? nil : variable(text, depth: depth)
		case .propertyFetch, .methodCall, .staticCall, .staticPropertyFetch:
			guard children.count > 1, !asks(for: text), !isAssigned(text),
			      let owners = [.propertyFetch, .methodCall].contains(tree.nodes[node].kind)
			      ? classes(of: children[0], depth: depth + 1) : named(children[0]) else { return nil }
			let isMethod = [.methodCall, .staticCall].contains(tree.nodes[node].kind)
			guard tree.nodes[children[1]].kind == (tree.nodes[node].kind == .staticPropertyFetch ? .variable : .name) else { return nil }
			let written = tree.text(of: children[1])
			let name = tree.nodes[node].kind == .staticPropertyFetch ? String(written.dropFirst()) : written
			// Without its whole class a member could come from elsewhere.
			for owner in owners where hierarchy(of: owner) == nil { return nil }
			guard let member = member(name, isMethod ? .method : .property, of: owners).first else { return nil }
			let result = PHPType.unique(member.symbol.type.certainClasses.flatMap { $0 == "static" ? owners : [$0] })
			return result.isEmpty ? nil : result
		default: return nil
		}
	}

	/// A parameter with a type, or a variable assigned once.
	private mutating func variable(_ text: String, depth: Int) -> [String]? {
		var level = finder.chain.count
		while let at = finder.chain.prefix(level).lastIndex(where: { Self.functions.contains(tree.nodes[$0].kind) }) {
			let owner = finder.chain[at]
			var values: [Int] = [], isParameter: Int?
			for parameter in tree.child(owner, .parameterList).map({ tree.children(of: $0, .parameter) }) ?? []
			where tree.child(parameter, .variable).map(tree.text(of:)) == text { isParameter = parameter }
			var stack = tree.children(of: owner).filter { ![.parameterList, .closureUse].contains(tree.nodes[$0].kind) }
			while let node = stack.popLast() {
				let children = tree.children(of: node)
				switch tree.nodes[node].kind {
				case .closure, .function, .classBody: continue
				case .assignment where children.first.map(tree.text(of:)) == text:
					guard word(after: children[0]) == "=", children.count > 1 else { return nil }
					values.append(children[1])
				case .foreachStatement, .catchClause, .global, .staticVariables, .unset, .listExpression:
					let targets = tree.nodes[node].kind == .foreachStatement ? Array(children.dropFirst().dropLast()) : children
					if targets.contains(where: { holds(text, $0) }) { return nil }
				case .assignment where children.first.map({ [.arrayLiteral, .listExpression].contains(tree.nodes[$0].kind) }) == true:
					if holds(text, children[0]) { return nil }
				default: break
				}
				stack += children
			}
			if let parameter = isParameter {
				guard values.isEmpty, !tree.nodes[parameter].modifiers.contains(.variadic) else { return nil }
				let type = tree.writtenType(of: parameter).resolved(in: finder.scope, owner: finder.enclosingType())
				return type.classes.isEmpty || type.classes.contains("static") ? nil : type.classes
			}
			if values.count == 1 {
				// Not inside its own value, and not where a doc comment says otherwise.
				guard !finder.chain.contains(values[0]), tree.documentation(of: values[0])?.variables.isEmpty != false,
				      !words(of: owner).contains("@var") else { return nil }
				return classes(of: values[0], depth: depth + 1)
			}
			guard values.isEmpty, tree.nodes[owner].kind == .arrowFunction else { return nil }
			level = at
		}
		return nil
	}

	private func holds(_ text: String, _ node: Int) -> Bool {
		tree.tokens[Int(tree.nodes[node].firstToken)..<Int(tree.nodes[node].endToken)].contains { $0.kind == .variable && tree.text(of: $0) == text }
	}

	/// The outermost function around.
	private var outer: Int? { finder.chain.first { Self.functions.contains(tree.nodes[$0].kind) } }

	/// Whether the code around may check what the object is.
	private mutating func asks(for text: String, _ checks: Set<String> = Self.checks) -> Bool {
		guard let outer else { return true }
		let words = words(of: outer)
		if !words.isDisjoint(with: checks) { return true }
		return values(in: outer).asked.contains(text)
	}

	/// Whether the function gives the expression a value, which may be more than its type says.
	private mutating func isAssigned(_ text: String) -> Bool {
		outer.map { values(in: $0).targets.contains(text) } ?? true
	}

	private mutating func values(in outer: Int) -> (function: Int, targets: Set<String>, asked: Set<String>) {
		if let assigned, assigned.function == outer { return assigned }
		var targets: Set<String> = [], asked: Set<String> = []
		var stack = [outer]
		while let node = stack.popLast() {
			let children = tree.children(of: node)
			if let first = children.first {
				if tree.nodes[node].kind == .assignment { targets.insert(tree.text(of: first)) }
				if tree.nodes[node].kind == .classConstFetch, tree.nodes[first].kind != .name { asked.insert(tree.text(of: first)) }
			}
			stack += children
		}
		assigned = (outer, targets, asked)
		return (outer, targets, asked)
	}

	private mutating func words(of node: Int) -> Set<String> {
		if let words = words[node] { return words }
		var result: Set<String> = []
		for token in tree.tokens[Int(tree.nodes[node].firstToken)..<Int(tree.nodes[node].endToken)] {
			if token.kind == .ident || token.kind == .name {
				result.insert(PHPNameScope.plain(tree.text(of: token)).lowercased())
			} else if token.kind == .docComment, tree.text(of: token).contains("@var") {
				result.insert("@var")
			}
		}
		words[node] = result
		return result
	}

	// MARK: Arguments

	private mutating func checkArguments(_ node: Int) {
		let list = tree.child(node, .argumentList)
		guard list != nil || tree.nodes[node].kind == .newExpression, let arguments = list.map(tree.arguments(of:)) ?? [], list.map(isCallable) != true,
		      let (name, declared) = callee(of: node), let arity = declared.first?.symbol.arity,
		      declared.allSatisfy({ $0.symbol.arity == arity }) else { return }
		let count = arguments.count
		if count < arity.required, arguments.allSatisfy({ $0.name == nil }) {
			found.append(PHPInspection(kind: .missingArguments, name: tree.text(of: name), range: bytes(name), count: count, limit: Int(arity.required)))
		} else if let maximum = arity.maximum, count > maximum {
			found.append(PHPInspection(kind: .extraArguments, name: tree.text(of: name), range: bytes(name), count: count, limit: Int(maximum)))
		}
	}

	/// The classes a call certainly gives, all of them known.
	mutating func resultClasses(of call: Int) -> [String]? {
		let found: [String]?
		if tree.nodes[call].kind == .call {
			guard let name = tree.children(of: call).first, tree.nodes[name].kind == .name else { return nil }
			found = finder.functions(tree.text(of: name)).first?.symbol.type.certainClasses
		} else {
			found = classes(of: call)
		}
		guard let found, !found.isEmpty, found.allSatisfy({ !finder.lookup([$0]).isEmpty }) else { return nil }
		return found
	}

	/// The node with the name of what a call calls, and its declarations.
	mutating func callee(of node: Int) -> (name: Int, declared: [PHPIndex.Declaration])? {
		let children = tree.children(of: node)
		guard let first = children.first else { return nil }
		var declared: [PHPIndex.Declaration] = []
		var name = first
		switch tree.nodes[node].kind {
		case .call:
			guard tree.nodes[first].kind == .name, !PHPInspection.constructs.contains(tree.text(of: first).lowercased()) else { return nil }
			declared = finder.functions(tree.text(of: first))
		case .newExpression:
			guard tree.nodes[first].kind == .name, let classes = named(first), classes.count == 1, hierarchy(of: classes[0]) != nil else { return nil }
			declared = member("__construct", .method, of: classes)
		default:
			guard children.count > 1, tree.nodes[children[1]].kind == .name,
			      let classes = tree.nodes[node].kind == .methodCall ? classes(of: first) : named(first) else { return nil }
			for one in classes where hierarchy(of: one) == nil { return nil }
			name = children[1]
			declared = member(tree.text(of: name), .method, of: classes)
		}
		return (name, declared)
	}

	/// `strlen(...)`.
	private func isCallable(_ list: Int) -> Bool {
		tree.children(of: list).isEmpty && tree.text(of: list).contains("...")
	}

	// MARK: Unused variables

	/// Variables a function only gives values to.
	private mutating func checkVariables(_ owner: Int) {
		guard tree.child(owner, .block) != nil, words(of: owner).isDisjoint(with: Self.variableReaders) else { return }
		var values: [String: [Int]] = [:]
		/// Tokens of the assigned names.
		var targets: Set<Int32> = []
		var stack = tree.children(of: owner)
		while let node = stack.popLast() {
			let children = tree.children(of: node), kind = tree.nodes[node].kind
			if kind == .dynamicVariable { return }
			// What is inside another function belongs to it, and only reads from here.
			if Self.functions.contains(kind) || kind == .classBody { continue }
			if kind == .expressionStatement, let assignment = children.first, tree.nodes[assignment].kind == .assignment {
				let sides = tree.children(of: assignment)
				if sides.count == 2, tree.nodes[sides[0]].kind == .variable, word(after: sides[0]) == "=",
				   // `$a = &$b` ties two names together.
				   !isReference(sides[1], after: sides[0]) {
					values[tree.text(of: sides[0]), default: []].append(sides[0])
					targets.insert(tree.nodes[sides[0]].firstToken)
				}
			}
			stack += children
		}
		guard !values.isEmpty else { return }
		for at in tree.nodes[owner].firstToken..<tree.nodes[owner].endToken where !targets.contains(at) {
			let token = tree.tokens[Int(at)]
			if token.kind == .variable { values[tree.text(of: token)] = nil }
			// `@var Type $name` is no use, a name in a template of a string is.
			if token.kind == .heredoc || token.kind == .stringPart {
				let text = tree.text(of: token)
				for name in values.keys where text.contains(name) { values[name] = nil }
			}
		}
		for (name, nodes) in values where name != "$this" && !name.hasPrefix("$_") {
			for node in nodes { found.append(PHPInspection(kind: .unusedVariable, name: name, range: bytes(node))) }
		}
	}

	private func isReference(_ value: Int, after target: Int) -> Bool {
		let between = tree.tokens[Int(tree.nodes[target].endToken)..<Int(tree.nodes[value].firstToken)]
		return between.contains { tree.text(of: $0) == "&" } || tree.text(of: value).hasPrefix("&")
	}

	// MARK: Unused private members

	private mutating func checkPrivate(_ type: Int) {
		guard let body = tree.child(type, .classBody) else { return }
		let members = tree.children(of: body)
		// A trait may use what the class has.
		let traits = members.filter { tree.nodes[$0].kind == .traitUse }
			.flatMap { tree.children(of: $0, .name) }.map { finder.scope.resolveClass(tree.text(of: $0)).lowercased() }
		guard traits.allSatisfy({ $0 == "nette\\smartobject" }) else { return }
		var candidates: [(name: String, node: Int, kind: PHPSymbol.Kind)] = [], promoted: Set<Int> = []
		for member in members where tree.nodes[member].modifiers.contains(.private) && tree.child(member, .attributeGroup) == nil {
			switch tree.nodes[member].kind {
			case .method:
				if let name = tree.child(member, .name), !tree.text(of: name).hasPrefix("__") { candidates.append((tree.text(of: name).lowercased(), name, .method)) }
			case .property:
				for element in tree.children(of: member, .propertyElement) {
					if let name = tree.child(element, .variable) { candidates.append((String(tree.text(of: name).dropFirst()), name, .property)) }
				}
			case .classConst:
				for element in tree.children(of: member, .constElement) {
					if let name = tree.child(element, .name) { candidates.append((tree.text(of: name), name, .classConstant)) }
				}
			default: break
			}
		}
		for method in members where tree.nodes[method].kind == .method && tree.child(method, .name).map({ tree.text(of: $0).lowercased() }) == "__construct" {
			for parameter in tree.child(method, .parameterList).map({ tree.children(of: $0, .parameter) }) ?? []
			where tree.nodes[parameter].modifiers.contains(.private) && tree.child(parameter, .attributeGroup) == nil {
				guard let name = tree.child(parameter, .variable) else { continue }
				candidates.append((String(tree.text(of: name).dropFirst()), name, .property))
				promoted.insert(name)
			}
		}
		guard !candidates.isEmpty else { return }
		let own = Set(candidates.map { tree.nodes[$0.node].firstToken })
		var written: Set<String> = [], lowered: Set<String> = [], variables: Set<String> = [], strings = ""
		var readsProperties = false
		var previous = "", isDynamic = false
		for (at, token) in tree.tokens.enumerated() where !token.isTrivia && !own.contains(Int32(at)) {
			let text = tree.text(of: token)
			switch token.kind {
			case .ident, .name:
				written.insert(text)
				lowered.insert(text.lowercased())
				if ["get_object_vars", "get_class_vars", "reflectionclass", "reflectionobject"].contains(PHPNameScope.plain(text).lowercased()) { readsProperties = true }
			case .variable:
				// `self::$name`, or the promoted parameter itself.
				variables.insert(text)
				// `$this->$name` can be any of them.
				if previous == "->" || previous == "?->" { isDynamic = true }
				if previous == "::" { written.insert(String(text.dropFirst())) }
			case .string, .heredoc, .stringPart: strings += text + "\n"
			default:
				if text == "{", previous == "->" || previous == "?->" || previous == "::" { isDynamic = true }
			}
			previous = text
		}
		// `foreach ($this as …)`, `(array) $this`.
		if tree.text(of: type).contains(#/(\(array\)\s*|foreach\s*\(\s*)\$this\b(?!\s*->)/#) { readsProperties = true }
		for candidate in candidates {
			let isUsed = switch candidate.kind {
			case .method: isDynamic || lowered.contains(candidate.name)
			case .property: isDynamic || readsProperties || written.contains(candidate.name)
				|| promoted.contains(candidate.node) && variables.contains("$" + candidate.name)
			default: written.contains(candidate.name)
			}
			guard !isUsed, strings.range(of: candidate.name, options: .caseInsensitive) == nil else { continue }
			found.append(PHPInspection(kind: .unusedPrivate, name: tree.text(of: candidate.node), range: bytes(candidate.node)))
		}
	}

	// MARK: Tokens

	private func bytes(_ node: Int) -> Range<Int> {
		Int(tree.tokens[Int(tree.nodes[node].firstToken)].start)..<Int(tree.tokens[Int(tree.nodes[node].endToken) - 1].end)
	}

	private func word(after node: Int) -> String {
		var i = Int(tree.nodes[node].endToken)
		while i < tree.tokens.count, tree.tokens[i].isTrivia { i += 1 }
		return i < tree.tokens.count ? tree.text(of: tree.tokens[i]) : ""
	}
}
