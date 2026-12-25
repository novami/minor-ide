/// Types that depend on how the code is used: the templates of classes and functions, the callbacks
/// given to them and the values inside of collections.
nonisolated extension PHPDefinition {
	/// Return statements of one closure looked at.
	private static let maxReturns = 20
	/// Built-in types that give their values in a loop.
	private static let iterables: Set<String> = [
		"arrayaccess", "arrayiterator", "arrayobject", "generator", "iterator", "iteratoraggregate", "iteratoriterator", "outeriterator",
		"seekableiterator", "splfixedarray", "spldoublylinkedlist", "splobjectstorage", "splqueue", "splstack", "traversable", "weakmap",
	]

	/// A type with what the templates of its class stand for.
	private struct Applied {
		var symbol: PHPSymbol
		var templates: [String: PHPType] = [:]

		init(_ symbol: PHPSymbol, _ arguments: [PHPType]) {
			self.symbol = symbol
			templates = symbol.generics?.assign(arguments) ?? [:]
		}

		/// The arguments the class gives to the named parent, interface or trait.
		func arguments(of name: String) -> [PHPType] {
			let lowered = name.lowercased()
			return symbol.generics?.ancestors.first { $0.name.lowercased() == lowered }?.arguments.map { $0.replacing(templates) } ?? []
		}
	}

	/// The type itself and all it inherits, breadth first, until `body` returns something.
	private mutating func ancestors<T>(of start: [Applied], _ body: (Applied) -> T?) -> T? {
		var level = start
		var seen = Set(start.map { $0.symbol.name.lowercased() })
		while !level.isEmpty, seen.count <= Self.maxTypes {
			for type in level { if let result = body(type) { return result } }
			var next: [Applied] = []
			for type in level {
				for name in type.symbol.traits + type.symbol.extends + type.symbol.implements where seen.insert(name.lowercased()).inserted {
					let arguments = type.arguments(of: name)
					next += lookup([name]).map { Applied($0.symbol, arguments) }
				}
			}
			level = next
		}
		return nil
	}

	private mutating func applied(_ part: PHPType.Part) -> [Applied] {
		part.kind == .named && !part.name.isEmpty ? lookup([part.name]).map { Applied($0.symbol, part.arguments) } : []
	}

	// MARK: Members

	/// The member an access reads or calls.
	private struct Member {
		var symbol: PHPSymbol
		var templates: [String: PHPType]
		var owner: [PHPType.Part]
		/// The type that declares it.
		var declaring = ""
	}

	private mutating func member(of node: Int, in given: Receiver? = nil, before use: Int, depth: Int) -> (member: Member?, receiver: Receiver, name: String)? {
		let children = tree.children(of: node)
		guard children.count > 1 else { return nil }
		let access = tree.nodes[node].kind
		guard tree.nodes[children[1]].kind == (access == .staticPropertyFetch ? .variable : .name),
		      let receiver = given ?? receiver(of: node, before: use, depth: depth) else { return nil }
		var name = tree.text(of: children[1])
		if access == .staticPropertyFetch { name = String(name.dropFirst()) }
		let kind: PHPSymbol.Kind = switch access {
		case .methodCall, .staticCall: .method
		case .classConstFetch: .enumCase
		default: .property
		}
		let written = receiver.written.parts.filter { $0.kind == .named && !$0.name.isEmpty }
		let start = receiver.types.map { type in
			Applied(type.symbol, written.first { $0.name.lowercased() == type.symbol.name.lowercased() }?.arguments ?? [])
		}
		let lowered = name.lowercased(), length = name.utf8.count
		let found = ancestors(of: start) { type -> Member? in
			type.symbol.members.first {
				$0.kind == kind && $0.name.utf8.count == length && (kind == .method ? $0.name.lowercased() == lowered : $0.name == name)
			}.map { Member(symbol: $0, templates: type.templates, owner: [], declaring: type.symbol.name) }
		}
		guard var found else { return (nil, receiver, name) }
		// Without repeats: a class declared twice would double the list at every link of a chain.
		for type in receiver.types where !type.symbol.name.isEmpty && !found.owner.contains(where: { $0.name == type.symbol.name }) {
			found.owner.append(written.first { $0.name.lowercased() == type.symbol.name.lowercased() } ?? .init(name: type.symbol.name))
		}
		return (found, receiver, name)
	}

	mutating func memberType(of node: Int, in given: Receiver? = nil, before use: Int, depth: Int) -> PHPType {
		guard let (member, receiver, name) = member(of: node, in: given, before: use, depth: depth) else { return PHPType() }
		if receiver.isShared {
			// Each class that uses the trait may have another type there.
			var result = PHPType()
			for type in receiver.types {
				guard budget > 1 else { return needsAllTraitUsers ? PHPType() : result }
				budget -= 1
				let one = Receiver(written: PHPType(classes: [type.symbol.name]), types: [type], isRelative: true)
				result.add(memberType(of: node, in: one, before: use, depth: depth))
			}
			return result
		}
		guard let member else {
			if tree.nodes[node].kind == .propertyFetch { return receiver.written.field(name) ?? rowType(name, of: receiver.written) }
			let enums = PHPType(classes: receiver.types.filter { $0.symbol.kind == .enumType }.map(\.symbol.name))
			guard tree.nodes[node].kind == .staticCall, !enums.isEmpty else { return PHPType() }
			switch name.lowercased() {
			case "from", "tryfrom": return enums
			case "cases": return PHPType(element: enums)
			default: return PHPType()
			}
		}
		if let known = PHPBuiltInValues.result(of: name, in: member.declaring) { return known.from(rows(of: node, name, receiver.written)) }
		var templates = member.templates
		if let generics = member.symbol.generics, member.symbol.type.hasTemplates {
			templates.merge(solve(generics, in: node, templates: templates, before: use, depth: depth)) { $1 }
		}
		return followed(member.symbol.type, in: receiver.types.map(\.symbol.name)).replacing(templates, owner: member.owner).withoutTemplates.from(rows(of: node, name, receiver.written))
	}

	mutating func callType(of node: Int, before use: Int, depth: Int) -> PHPType {
		guard let name = tree.children(of: node).first else { return PHPType() }
		guard tree.nodes[name].kind == .name else {
			// A closure or an object with `__invoke()`.
			let called = type(of: name, before: use, depth: depth)
			var result = called.callables.reduce(into: PHPType()) { result, one in one.arguments.last.map { result.add($0) } }
			for part in called.parts where part.name != "Closure" {
				let method = ancestors(of: applied(part)) { type in
					type.symbol.members.first { $0.kind == .method && $0.name.lowercased() == "__invoke" }
						.map { $0.type.replacing(type.templates, owner: [part]) }
				}
				if let method { result.add(method.withoutTemplates) }
			}
			return result
		}
		guard let (type, generics) = function(tree.text(of: name)) else { return PHPType() }
		guard let generics, type.hasTemplates else { return type }
		return type.replacing(solve(generics, in: node, templates: [:], before: use, depth: depth)).withoutTemplates
	}

	private mutating func function(_ name: String) -> (type: PHPType, generics: PHPGenerics?)? {
		guard let symbol = functions(name).first?.symbol else { return nil }
		if symbol.generics == nil, let known = PHPBuiltInGenerics.functions[symbol.name.lowercased()] { return known }
		return (symbol.type, symbol.generics)
	}

	/// `new Foo(…)`, `new $class` and `new class extends Foo {}`.
	mutating func created(_ node: Int, before use: Int, depth: Int) -> PHPType {
		guard let first = tree.children(of: node).first else { return PHPType() }
		guard tree.nodes[first].kind != .anonymousClass else {
			let own = PHPSymbolCollector.anonymousClass(at: first, of: tree, scope: scope)
			return PHPType(classes: own.extends + own.implements)
		}
		guard tree.nodes[first].kind == .name else { return type(of: first, before: use, depth: depth).namedClasses }
		var result = PHPType(classes: classNames(tree.text(of: first)))
		if result.parts.count == 1, PHPBuiltInValues.wrappers.contains(result.parts[0].name.lowercased()),
		   let wrapped = tree.child(node, .argumentList).flatMap({ tree.children(of: $0).first }) {
			let value = element(of: type(of: wrapped, before: use, depth: depth + 1), depth: depth + 1)
			if !value.isEmpty { result.parts[0].arguments = [value] }
			return result
		}
		guard result.parts.count == 1, let own = lookup([result.parts[0].name]).first?.symbol, let templates = own.generics?.templates,
		      !templates.isEmpty else { return result }
		let constructor = ancestors(of: [Applied(own, [])]) { type in
			type.symbol.members.first { $0.kind == .method && $0.name.lowercased() == "__construct" }
		}
		guard let generics = constructor?.generics else { return result }
		let solved = solve(generics, in: node, templates: [:], before: use, depth: depth)
		if !solved.isEmpty { result.parts[0].arguments = templates.map { solved[$0.key] ?? $0.bound } }
		return result
	}

	// MARK: Templates

	/// The arguments of a call for the parameter.
	func arguments(of call: Int, for parameter: PHPGenerics.Parameter) -> [Int] {
		guard let list = tree.child(call, .argumentList) else { return [] }
		var result: [Int] = []
		for (position, argument) in tree.children(of: list).enumerated() {
			guard tree.nodes[argument].kind == .argument else {
				if position == parameter.position || parameter.isVariadic && position > parameter.position { result.append(argument) }
				continue
			}
			// What an unpacked array holds may go anywhere.
			if tree.nodes[argument].modifiers.contains(.variadic) { break }
			let parts = tree.children(of: argument)
			if parts.count == 2, tree.text(of: parts[0]) == parameter.name { result.append(parts[1]) }
		}
		return result
	}

	/// What the templates of a function stand for in the call, at least their bounds. `skipped` is an argument
	/// that waits for the answer itself.
	private mutating func solve(_ generics: PHPGenerics, in call: Int, templates: [String: PHPType], before use: Int, depth: Int,
	                            skipped: Int? = nil) -> [String: PHPType] {
		var found: [String: PHPType] = [:]
		for parameter in generics.parameters where parameter.type.hasTemplates {
			let pattern = parameter.type.replacing(templates)
			for argument in arguments(of: call, for: parameter) where argument != skipped {
				if skipped != nil, [.closure, .arrowFunction].contains(tree.nodes[argument].kind) { continue }
				match(pattern, type(of: argument, before: use, depth: depth + 1), into: &found, depth: depth)
			}
		}
		return generics.bounds.merging(found) { $1 }
	}

	/// Finds what the templates in `pattern` stand for when it describes `actual`.
	private mutating func match(_ pattern: PHPType, _ actual: PHPType, into found: inout [String: PHPType], depth: Int) {
		guard depth < Self.maxDepth, !actual.isEmpty else { return }
		for part in pattern.parts {
			switch part.kind {
			case .template:
				// Of `T|array<T>` an array is the second one.
				let own = actual.parts.filter { one in one.kind == .named || !pattern.parts.contains { $0.kind == one.kind } }
				if !own.isEmpty { found[part.name, default: PHPType()].add(PHPType(parts: own)) }
			case .array:
				guard let value = part.arguments.last, value.hasTemplates else { continue }
				match(value, element(of: actual, depth: depth + 1), into: &found, depth: depth + 1)
			case .classString:
				guard let named = part.arguments.first, named.hasTemplates else { continue }
				match(named, actual.namedClasses, into: &found, depth: depth + 1)
			case .callable:
				guard let result = part.arguments.last, result.hasTemplates else { continue }
				for callable in actual.callables { callable.arguments.last.map { match(result, $0, into: &found, depth: depth + 1) } }
			case .named:
				guard part.arguments.contains(where: \.hasTemplates) else { continue }
				for one in actual.parts {
					let arguments = arguments(of: one, as: part.name)
					if arguments.isEmpty, Self.iterables.contains(part.name.lowercased()) {
						part.arguments.last.map { match($0, element(of: PHPType(parts: [one]), depth: depth + 1), into: &found, depth: depth + 1) }
					}
					for (inner, argument) in zip(part.arguments, arguments) { match(inner, argument, into: &found, depth: depth + 1) }
				}
			}
		}
	}

	/// The arguments of the class `name` that the type is or inherits.
	private mutating func arguments(of part: PHPType.Part, as name: String) -> [PHPType] {
		let lowered = name.lowercased()
		if part.name.lowercased() == lowered { return part.arguments }
		return ancestors(of: applied(part)) { type in
			let inherited = type.arguments(of: lowered)
			return inherited.isEmpty ? nil : inherited
		} ?? []
	}

	// MARK: Values

	/// The type of the values inside: of an array, a collection or an iterator.
	mutating func element(of type: PHPType, depth: Int) -> PHPType {
		guard depth < Self.maxDepth else { return PHPType() }
		var result = PHPType()
		for part in type.parts {
			if part.kind == .array {
				if let value = part.arguments.last { result.add(value) } else { for field in part.fields { result.add(field.type) } }
			} else if part.kind == .named, !part.arguments.isEmpty {
				result.add(iterated(part, depth: depth + 1).from(part.rows))
			}
		}
		// `Selection|User[]` says it all by the array.
		if result.isEmpty { for part in type.parts where part.kind == .named && part.arguments.isEmpty { result.add(iterated(part, depth: depth + 1).from(part.rows)) } }
		return result
	}

	private mutating func iterated(_ part: PHPType.Part, depth: Int) -> PHPType {
		func value(_ name: String, _ arguments: [PHPType]) -> PHPType? {
			guard Self.iterables.contains(name.lowercased()), !arguments.isEmpty else { return nil }
			let result = arguments.count == 1 || name.lowercased() == "splobjectstorage" ? arguments[0] : arguments[1]
			return result.isEmpty ? nil : result
		}
		if let own = value(part.name, part.arguments) { return own }
		let start = applied(part)
		if part.arguments.isEmpty, let known = ancestors(of: start, { PHPBuiltInValues.elements[$0.symbol.name.lowercased()] }) { return PHPType(classes: [known]) }
		let inherited = ancestors(of: start) { type -> PHPType? in
			for ancestor in type.symbol.generics?.ancestors ?? [] {
				if let value = value(ancestor.name, type.arguments(of: ancestor.name)) { return value.withoutTemplates }
			}
			return nil
		}
		if let inherited, !inherited.isEmpty { return inherited }
		for method in ["getiterator", "current", "offsetget"] {
			let returned = ancestors(of: start) { type in
				type.symbol.members.first { $0.kind == .method && $0.name.lowercased() == method }
					.map { $0.type.replacing(type.templates, owner: [part]).withoutTemplates }
			} ?? PHPType()
			let result = method == "getiterator" ? element(of: returned, depth: depth + 1) : returned
			if !result.isEmpty { return result }
		}
		return part.arguments.last ?? PHPType()
	}

	// MARK: Callbacks

	/// Runs `body` as if the name asked about stood at the token.
	mutating func inPlace<T>(of token: Int, _ body: (inout Self) -> T) -> T {
		let saved = chain
		chain = path(ofToken: token)
		defer { chain = saved }
		return body(&self)
	}

	/// What a closure returns.
	mutating func result(of closure: Int, depth: Int) -> PHPType {
		prepareFlow()
		let children = tree.children(of: closure)
		if let written = tree.child(closure, .returnType).map({ tree.writtenType(of: $0) }), !written.isEmpty { return resolved(written) }
		var values: [Int] = []
		if tree.nodes[closure].kind == .arrowFunction {
			values = children.suffix(1)
		} else if let body = tree.child(closure, .block) {
			var stack = [body]
			while let node = stack.popLast(), values.count < Self.maxReturns {
				let kind = tree.nodes[node].kind
				if Self.functionKinds.contains(kind) || kind == .classBody { continue }
				if kind == .returnStatement { values += tree.children(of: node) } else { stack += tree.children(of: node).reversed() }
			}
		}
		var result = PHPType()
		for value in values {
			let token = Int(tree.nodes[value].firstToken)
			result.add(inPlace(of: token) { $0.type(of: value, before: token, depth: depth + 1) })
		}
		return result
	}

	/// The type of a parameter, for one of a closure also from the function that calls it.
	mutating func parameterType(_ written: PHPType, _ position: Int, of owner: Int, depth: Int) -> PHPType {
		let isOpen = written.parts.allSatisfy { $0.kind == .array && $0.arguments.isEmpty }
		guard [.closure, .arrowFunction].contains(tree.nodes[owner].kind), depth < Self.maxDepth, isOpen || written.hasRows else {
			return givenRows(written, position, of: owner, depth: depth)
		}
		var list = Int(parents[owner])
		if list >= 0, tree.nodes[list].kind == .argument { list = Int(parents[list]) }
		guard list >= 0, tree.nodes[list].kind == .argumentList else { return written }
		let call = Int(parents[list]), token = Int(tree.nodes[call].firstToken)
		let expected = inPlace(of: token) { $0.callback(owner, in: call, before: token, depth: depth + 1) }
		// The last one is the result.
		guard let expected, position < expected.arguments.count - 1 else { return written }
		// `fn(ActiveRow $user)` says what it is, but not of which table.
		return isOpen ? written.refined(by: expected.arguments[position]) : written.from(expected.arguments[position].firstRows)
	}

	/// The signature that the called function asks of the closure.
	private mutating func callback(_ closure: Int, in call: Int, before use: Int, depth: Int) -> PHPType.Part? {
		var generics: PHPGenerics?, templates: [String: PHPType] = [:], owner: [PHPType.Part] = []
		switch tree.nodes[call].kind {
		case .call:
			guard let name = tree.children(of: call).first, tree.nodes[name].kind == .name else { return nil }
			generics = function(tree.text(of: name))?.generics
		case .methodCall, .staticCall:
			guard let member = member(of: call, before: use, depth: depth)?.member else { return nil }
			(generics, templates, owner) = (member.symbol.generics, member.templates, member.owner)
		case .newExpression:
			guard let name = tree.child(call, .name) else { return nil }
			generics = ancestors(of: lookup(classNames(tree.text(of: name))).map { Applied($0.symbol, []) }) { type in
				type.symbol.members.first { $0.kind == .method && $0.name.lowercased() == "__construct" }
			}?.generics
		default: return nil
		}
		guard let generics, let parameter = generics.parameters.first(where: { arguments(of: call, for: $0).contains(closure) }),
		      let signature = parameter.type.callables.first else { return nil }
		if PHPType(parts: [signature]).hasTemplates {
			templates.merge(solve(generics, in: call, templates: templates, before: use, depth: depth, skipped: closure)) { $1 }
		}
		return PHPType(parts: [signature]).replacing(templates, owner: owner).withoutTemplates.parts.first
	}
}

/// What the doc comments of built-in functions would say. Reflection does not tell what is inside of arrays.
nonisolated enum PHPBuiltInGenerics {
	/// `V` and `R` are templates, `name: parameters → result`.
	private static let signatures = [
		"array_all": "array<V> $array, callable(V): bool $callback → bool",
		"array_any": "array<V> $array, callable(V): bool $callback → bool",
		"array_chunk": "array<V> $array → array<array<V>>",
		"array_diff": "array<V> $array → array<V>",
		"array_diff_key": "array<V> $array → array<V>",
		"array_fill": "int $start_index, int $count, V $value → array<V>",
		"array_fill_keys": "array $keys, V $value → array<V>",
		"array_filter": "array<V> $array, callable(V): bool $callback → array<V>",
		"array_find": "array<V> $array, callable(V): bool $callback → V",
		"array_find_key": "array<V> $array, callable(V): bool $callback → string",
		"array_first": "array<V> $array → V",
		"array_intersect_key": "array<V> $array → array<V>",
		"array_last": "array<V> $array → V",
		"array_map": "callable(V): R $callback, array<V> $array → array<R>",
		"array_merge": "array<V> ...$arrays → array<V>",
		"array_pad": "array<V> $array, int $length, V $value → array<V>",
		"array_pop": "array<V> $array → V",
		"array_reduce": "array<V> $array, callable(R, V): R $callback, R $initial → R",
		"array_replace": "array<V> $array, array<V> ...$replacements → array<V>",
		"array_reverse": "array<V> $array → array<V>",
		"array_shift": "array<V> $array → V",
		"array_slice": "array<V> $array → array<V>",
		"array_splice": "array<V> $array → array<V>",
		"array_unique": "array<V> $array → array<V>",
		"array_values": "array<V> $array → array<V>",
		"array_walk": "array<V> $array, callable(V): void $callback → bool",
		"call_user_func": "callable(): R $callback → R",
		"clone": "V $object → V",
		"current": "array<V> $array → V",
		"end": "array<V> $array → V",
		"iterator_apply": "iterable<V> $iterator → int",
		"iterator_to_array": "iterable<V> $iterator → array<V>",
		"next": "array<V> $array → V",
		"prev": "array<V> $array → V",
		"reset": "array<V> $array → V",
		"uasort": "array<V> $array, callable(V, V): int $callback → bool",
		"usort": "array<V> $array, callable(V, V): int $callback → bool",
	]

	static let functions: [String: (type: PHPType, generics: PHPGenerics?)] = signatures.mapValues { text in
		let parts = text.components(separatedBy: " → ")
		// A comma inside of brackets is not followed by the name of a parameter.
		var parameters: [String] = []
		for piece in parts[0].components(separatedBy: ", ") {
			if let last = parameters.last, !last.contains("$") { parameters[parameters.count - 1] = last + ", " + piece } else { parameters.append(piece) }
		}
		let comment = "/**\n@template V\n@template R\n@return \(parts[1])\n" + parameters.map { "@param " + $0 + "\n" }.joined() + "*/"
		let documentation = PHPDocComment(comment)
		let scope = PHPNameScope()
		let (names, templates) = PHPGenerics.names(in: documentation, suffix: "()", scope: scope, owner: nil)
		let described = parameters.enumerated().compactMap { position, text -> PHPGenerics.Parameter? in
			let name = String(text[text.index(after: text.lastIndex(of: "$") ?? text.startIndex)...])
			guard let type = documentation.parameters[name]?.resolved(in: scope, owner: nil, names: names), type.hasTemplates else { return nil }
			return .init(name: name, position: position, isVariadic: text.contains("..."), type: type)
		}
		let result = documentation.returns?.resolved(in: scope, owner: nil, names: names) ?? PHPType()
		return (result, PHPGenerics(templates: templates, parameters: described))
	}
}

/// What built-in classes hold, which PHP itself declares only as `array`, `mixed` or `Iterator`.
nonisolated enum PHPBuiltInValues {
	/// The values a loop over the class gives.
	static let elements = [
		"dateperiod": "DateTimeInterface", "directoryiterator": "DirectoryIterator", "domnamednodemap": "DOMAttr", "domnodelist": "DOMElement",
		"filesystemiterator": "SplFileInfo", "phar": "PharFileInfo", "phardata": "PharFileInfo",
	]

	/// Iterators over the values of what they are created with.
	static let wrappers: Set<String> = [
		"arrayiterator", "arrayobject", "cachingiterator", "callbackfilteriterator", "infiniteiterator", "iteratoriterator", "limititerator",
		"norewinditerator", "recursivearrayiterator", "recursivecallbackfilteriterator", "recursivecachingiterator", "recursiveiteratoriterator",
		"recursiveregexiterator", "regexiterator",
	]

	/// The classes in the arrays that methods return.
	private static let arrays = [
		"getattributes": "ReflectionAttribute", "getcases": "ReflectionEnumBackedCase", "getinterfaces": "ReflectionClass", "getmethods": "ReflectionMethod",
		"getparameters": "ReflectionParameter", "getproperties": "ReflectionProperty", "getreflectionconstants": "ReflectionClassConstant",
		"gettraits": "ReflectionClass", "gettypes": "ReflectionNamedType",
	]
	private static let rows = ["nette\\database\\connection", "nette\\database\\context", "nette\\database\\explorer"]
	private static let objects = ["domnodelist::item": "DOMElement", "domxpath::query": "DOMNodeList"]

	static func result(of method: String, in type: String) -> PHPType? {
		let method = method.lowercased(), type = type.lowercased()
		if let one = objects[type + "::" + method] { return PHPType(classes: [one]) }
		if method == "fetchall", rows.contains(type) { return PHPType(element: PHPType(classes: ["Nette\\Database\\Row"])) }
		guard type.hasPrefix("reflection"), !type.contains("\\") else { return nil }
		return arrays[method].map { PHPType(element: PHPType(classes: [$0])) }
	}
}
