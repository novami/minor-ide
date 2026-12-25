/// Reads from the body of a method where the rows it returns are from.
nonisolated struct PHPReturnedRows {
	private let tree: PHPSyntaxTree
	/// What the variables of the method get, by their names.
	private var values: [String: [Int]] = [:]
	private var returned: [Int] = []
	/// Expressions still looked at. Variables given to each other lead to one another in many ways.
	private var left = 500

	/// Functions that give back the rows of their first argument.
	private static let passing: Set<String> = ["array_filter", "array_reverse", "array_slice", "array_values", "iterator_to_array"]

	/// nil when the body does not say, or names more places.
	static func source(of method: Int, in tree: PHPSyntaxTree) -> PHPRowSource? {
		var reader = PHPReturnedRows(method, tree)
		return reader.source()
	}

	/// The rows of a method that returns nothing but `[]` and the result of `fetchAll()`.
	static func fetchedRows(of method: Int, in tree: PHPSyntaxTree) -> PHPType? {
		var reader = PHPReturnedRows(method, tree)
		var isFetched = false
		for value in reader.returned {
			let children = tree.children(of: value)
			if tree.nodes[value].kind == .arrayLiteral, children.isEmpty { continue }
			guard tree.nodes[value].kind == .methodCall, children.count > 1, tree.text(of: children[1]).lowercased() == "fetchall" else { return nil }
			isFetched = true
		}
		guard isFetched, let source = reader.source(), source.call == nil else { return nil }
		// A statement gives plain rows.
		let isTable = reader.returned.allSatisfy { !tree.text(of: $0).contains(#/->\s*(query|fetchAll)\s*\(\s*[^)\s]/#) }
		return PHPType(element: PHPType(classes: [isTable ? "Nette\\Database\\Table\\ActiveRow" : "Nette\\Database\\Row"]))
	}

	private mutating func source() -> PHPRowSource? {
		var found: PHPRowSource?
		for value in returned {
			guard let source = source(of: value, [], 0) else { continue }
			guard found == nil || found == source else { return nil }
			found = source
		}
		return found
	}

	private init(_ method: Int, _ tree: PHPSyntaxTree) {
		self.tree = tree
		if tree.nodes[method].kind == .arrowFunction {
			returned = tree.children(of: method).suffix(1)
			return
		}
		var stack = tree.children(of: method)
		while let node = stack.popLast() {
			let children = tree.children(of: node)
			switch tree.nodes[node].kind {
			case .closure, .arrowFunction, .function, .classBody: continue
			case .returnStatement: children.first.map { returned.append($0) }
			case .assignment where children.count == 2:
				// `$rows = …`, `$rows[$id] = …` and `$rows[$id][] = …`
				var target = children[0]
				while tree.nodes[target].kind == .arrayAccess, let array = tree.children(of: target).first { target = array }
				if tree.nodes[target].kind == .variable { values[tree.text(of: target), default: []].append(children[1]) }
			case .foreachStatement where children.count > 2:
				for value in children[1..<(children.count - 1)] where tree.nodes[value].kind == .variable {
					values[tree.text(of: value), default: []].append(children[0])
				}
			default: break
			}
			stack += children
		}
	}

	private mutating func source(of node: Int, _ seen: Set<String>, _ depth: Int) -> PHPRowSource? {
		guard depth < 30, left > 0 else { return nil }
		left -= 1
		let children = tree.children(of: node)
		func inner(_ child: Int?) -> PHPRowSource? { child.flatMap { source(of: $0, seen, depth + 1) } }
		switch tree.nodes[node].kind {
		// Also one of the rows a method returns: `$this->all()[$id] ?? null`.
		case .parenthesized, .binary, .arrayAccess: return inner(children.first)
		case .assignment: return inner(children.last)
		case .ternary:
			for branch in children.count > 2 ? Array(children.dropFirst()) : children { if let found = inner(branch) { return found } }
			return nil
		case .variable:
			let name = tree.text(of: node)
			guard !seen.contains(name) else { return nil }
			let found = (values[name] ?? []).compactMap { source(of: $0, seen.union([name]), depth + 1) }
			return found.allSatisfy { $0 == found[0] } ? found.first : nil
		case .call:
			guard let name = children.first, tree.nodes[name].kind == .name, Self.passing.contains(tree.text(of: name).lowercased().drop { $0 == "\\" }.lowercased()) else { return nil }
			return inner(tree.child(node, .argumentList).flatMap { tree.children(of: $0).first })
		case .staticCall:
			guard children.count > 1, ["self", "static"].contains(tree.text(of: children[0]).lowercased()), tree.nodes[children[1]].kind == .name else { return nil }
			return PHPRowSource(call: .init(property: nil, method: tree.text(of: children[1])))
		case .methodCall:
			guard children.count > 1, tree.nodes[children[1]].kind == .name else { return nil }
			let method = tree.text(of: children[1]), argument = tree.child(node, .argumentList).flatMap { tree.children(of: $0).first }
			switch method.lowercased() {
			case "table":
				return argument.flatMap(tree.constantText).map(PHPRowSource.init(table:))
			case "query", "fetch", "fetchall":
				// Else it may be an own method of that name.
				if let statement = argument.flatMap({ EmbeddedSQL.read($0, in: tree) }) { return PHPRowSource(statement: statement.sql) }
			// The key may name a column, which only the database tells.
			case "ref", "related": return nil
			default: break
			}
			// `$cache->load('key', function () { return … })` gives what the function returns.
			let closures = (tree.child(node, .argumentList).map { tree.children(of: $0) } ?? []).filter { [.closure, .arrowFunction].contains(tree.nodes[$0].kind) }
			for closure in closures { if let given = Self.source(of: closure, in: tree) { return given } }
			let receiver = children[0]
			if tree.text(of: receiver) == "$this" { return PHPRowSource(call: .init(property: nil, method: method)) }
			if tree.nodes[receiver].kind == .propertyFetch {
				let access = tree.children(of: receiver)
				guard access.count > 1, tree.text(of: access[0]) == "$this", tree.nodes[access[1]].kind == .name else { return nil }
				return PHPRowSource(call: .init(property: tree.text(of: access[1]), method: method))
			}
			return inner(receiver)
		default: return nil
		}
	}
}

nonisolated extension PHPSyntaxTree {
	/// `'users'`, or `self::Table` when the file declares it as such a string.
	func constantText(_ node: Int) -> String? {
		var literal = node
		if nodes[node].kind == .classConstFetch {
			let children = children(of: node)
			guard children.count > 1, ["self", "static"].contains(text(of: children[0]).lowercased()) else { return nil }
			let name = text(of: children[1])
			guard let value = nodes.indices.lazy.compactMap({ index -> Int? in
				guard nodes[index].kind == .constElement else { return nil }
				let parts = self.children(of: index)
				return parts.count > 1 && text(of: parts[0]) == name ? parts[1] : nil
			}).first else { return nil }
			literal = value
		}
		guard nodes[literal].kind == .literal, let quote = text(of: literal).utf8.first, quote == UInt8(ascii: "'") || quote == UInt8(ascii: "\"") else { return nil }
		let written = text(of: literal)
		return written.utf8.count > 2 && !written.contains("\\") ? String(written.dropFirst().dropLast()) : nil
	}
}

nonisolated extension PHPType {
	/// The first source of rows in the type.
	var firstRows: PHPRowSource? {
		for part in parts {
			if let rows = part.rows { return rows }
			for argument in part.arguments { if let rows = argument.firstRows { return rows } }
		}
		return nil
	}

	/// The same with another source of all rows.
	func replacingRows(_ rows: PHPRowSource?) -> PHPType {
		var result = self
		for i in result.parts.indices {
			if result.parts[i].rows != nil { result.parts[i].rows = rows }
			result.parts[i].arguments = result.parts[i].arguments.map { $0.replacingRows(rows) }
		}
		return result
	}
}

nonisolated extension PHPDefinition {
	/// Methods followed from one that only calls another to the one that reads the rows.
	private static let maxCalls = 6
	/// Calls of a method that are asked what they give it.
	private static let maxCallers = 5

	/// Follows a method that returns the rows of another one. `classes` are what it was called on.
	mutating func followed(_ type: PHPType, in classes: [String]) -> PHPType {
		guard let call = type.firstRows?.call else { return type }
		var next = call, types = lookup(classes)
		for _ in 0..<Self.maxCalls {
			if let property = next.property {
				types = lookup(search(property, [.property], in: types).first?.symbol.type.classes ?? [])
			}
			guard let rows = search(next.method, [.method], in: types).first?.symbol.type.firstRows else { break }
			guard let further = rows.call else { return type.replacingRows(rows) }
			next = further
		}
		return type.replacingRows(nil)
	}

	/// The rows a parameter gets from the calls of the method in the same file.
	mutating func givenRows(_ written: PHPType, _ position: Int, of owner: Int, depth: Int) -> PHPType {
		guard followsTraitUsers, written.hasRows, written.firstRows == nil, tree.nodes[owner].kind == .method, depth < Self.maxDepth,
		      let name = tree.child(owner, .name).map({ tree.text(of: $0) }), let list = tree.child(owner, .parameterList) else { return written }
		let parameters = tree.children(of: list)
		guard parameters.indices.contains(position), let variable = tree.child(parameters[position], .variable),
		      typing.insert(Int(tree.nodes[variable].firstToken)).inserted else { return written }
		defer { typing.remove(Int(tree.nodes[variable].firstToken)) }
		let parameter = PHPGenerics.Parameter(name: String(tree.text(of: variable).dropFirst()), position: position, isVariadic: false, type: written)
		var result = PHPType(), found: [PHPRowSource] = []
		for call in calls(of: name).prefix(Self.maxCallers) {
			guard budget > Self.loopCost, let argument = arguments(of: call, for: parameter).first else { continue }
			budget -= Self.loopCost
			let token = Int(tree.nodes[argument].firstToken)
			let given = inPlace(of: token) { $0.type(of: argument, before: token, depth: depth + 1) }
			for rows in PHPType.sources(in: given) where !found.contains(rows) {
				found.append(rows)
				result.add(written.from(rows))
			}
		}
		return found.isEmpty ? written : result
	}

	/// `$this->name(…)`, `self::name(…)` and `static::name(…)` in the file.
	private mutating func calls(of name: String) -> [Int] {
		if ownCalls == nil {
			var all: [String: [Int]] = [:]
			for node in tree.nodes.indices where tree.nodes[node].kind == .methodCall || tree.nodes[node].kind == .staticCall {
				let children = tree.children(of: node)
				guard children.count > 1, ["$this", "self", "static"].contains(tree.text(of: children[0])) else { continue }
				all[tree.text(of: children[1]).lowercased(), default: []].append(node)
			}
			ownCalls = all
		}
		return ownCalls?[name.lowercased()] ?? []
	}
}

nonisolated private extension PHPType {
	static func sources(in type: PHPType) -> [PHPRowSource] {
		type.parts.flatMap { part in (part.rows.map { [$0] } ?? []) + part.arguments.flatMap(sources) }
	}
}
