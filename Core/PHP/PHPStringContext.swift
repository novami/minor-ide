/// What the string at the caret of a PHP file may hold.
nonisolated struct PHPStringContext: Sendable {
	/// A statement, `caret` is the place in it.
	var sql: (statement: PHPEmbeddedSQL, caret: Int)?
	/// Known keys of the array that is read.
	var keys: [String] = []
	/// The name of a database table goes here.
	var wantsTable = false
	/// The name of a service of the container goes here.
	var wantsService = false
	/// Tables related to the row, as `ref()` and `related()` take them, with the columns that say so.
	var related: [(name: String, detail: String)] = []
	/// Database tables whose columns go here.
	var tables: [String] = []

	/// Methods of `Nette\Database` that take a column or an expression with columns.
	private static let columnMethods: Set<String> = [
		"group", "having", "max", "min", "order", "select", "sum", "where", "whereor", "fetchpairs", "fetchfield",
	]

	/// Whether the caret is in a string that follows a bracket or a comma, told from the bytes before it.
	static func isPossible(at offset: Int, before line: ArraySlice<UInt8>) -> Bool {
		var rest = line
		while let last = rest.last, PHPCompletion.isWord(last) || last == UInt8(ascii: ".") { rest.removeLast() }
		guard let quote = rest.popLast(), quote == UInt8(ascii: "'") || quote == UInt8(ascii: "\"") else { return false }
		while let last = rest.last, last.isASCIISpace { rest.removeLast() }
		return rest.last == UInt8(ascii: "[") || rest.last == UInt8(ascii: "(")
	}

	static func find(at offset: Int, source: [UInt8], path: String, index: PHPIndex, database: PHPDatabase? = nil,
	                 unsaved: @escaping (String) -> [UInt8]? = { _ in nil }) -> PHPStringContext? {
		guard offset > 0, offset <= source.count else { return nil }
		let whole = PHPParser.parse(source)
		if let statement = PHPEmbeddedSQL.at(offset, in: whole) {
			return PHPStringContext(sql: (statement, offset - statement.range.lowerBound))
		}
		var start = offset, end = offset
		while start > 0, PHPCompletion.isWord(source[start - 1]) { start -= 1 }
		while end < source.count, PHPCompletion.isWord(source[end]) { end += 1 }
		// Inside a longer expression as `'id > ? AND na'`.
		var open = start
		while open > 0, source[open - 1] != UInt8(ascii: "'"), source[open - 1] != UInt8(ascii: "\""), source[open - 1] != 0x0A { open -= 1 }
		guard open > 0, source[open - 1] != 0x0A else { return nil }
		let quote = source[open - 1]
		var patched = Array(source[..<offset]) + Array("zz".utf8)
		if end < source.count, source[end] == quote {
			patched += source[end...]
		} else if let close = source[offset...].firstIndex(where: { $0 == quote || $0 == 0x0A }), source[close] == quote {
			patched += source[close...]
		} else {
			// The string is not closed yet, and neither is the bracket before it.
			let bracket = source[..<(open - 1)].last { !$0.isASCIISpace }
			patched.append(quote)
			if bracket == UInt8(ascii: "[") { patched.append(UInt8(ascii: "]")) }
			if bracket == UInt8(ascii: "(") { patched.append(UInt8(ascii: ")")) }
			patched += source[end...]
		}
		var finder = PHPDefinition(index: index, path: path, unsaved: unsaved, tree: PHPParser.parse(patched))
		finder.database = database
		finder.parsed[path] = PHPSymbolCollector.symbols(in: finder.tree)
		guard let token = finder.tree.tokens.firstIndex(where: { $0.kind == .string && Int($0.start) < offset && offset < Int($0.end) }) else { return nil }
		finder.readScope(before: token)
		finder.locate(token)
		return finder.stringContext(token)
	}

	fileprivate static func takesColumns(_ method: String) -> Bool { columnMethods.contains(method) }
}

nonisolated private extension PHPDefinition {
	mutating func stringContext(_ token: Int) -> PHPStringContext? {
		guard chain.count > 2, let node = chain.last, tree.nodes[node].kind == .literal else { return nil }
		var result = PHPStringContext()
		let parent = chain[chain.count - 2]
		switch tree.nodes[parent].kind {
		case .arrayAccess:
			guard let array = tree.children(of: parent).first, array != node else { return nil }
			let type = type(of: array, before: token)
			result.keys = PHPType.unique(type.parts.flatMap(\.fields).map(\.name) + type.rowSources.flatMap { $0.source.columns.map(\.name) })
			result.tables = type.tables
		case .argumentList:
			guard let (method, receiver) = called(by: parent, before: token) else { return nil }
			let isFirst = tree.children(of: parent).first == node
			result.wantsTable = isFirst && (method == "table" && receiver.parts.contains { $0.name.lowercased().hasPrefix("nette\\database\\") }
				|| ["ref", "related"].contains(method) && !receiver.tables.isEmpty)
			if isFirst, let database {
				for table in receiver.tables {
					if method == "ref" { result.related += database.references(from: table).map { ($0.name, "→ " + $0.table) } }
					if method == "related" { result.related += database.related(to: table).map { ($0.name, $0.column) } }
				}
			}
			result.wantsService = isFirst && ["getservice", "hasservice"].contains(method)
			if PHPStringContext.takesColumns(method), isFirst || method == "fetchpairs" { result.tables = receiver.tables }
		case .arrayElement:
			// `->insert(['name' => …])`.
			guard chain.count > 4, tree.children(of: parent).first == node, tree.nodes[chain[chain.count - 4]].kind == .argumentList,
			      let (method, receiver) = called(by: chain[chain.count - 4], before: token), ["insert", "update", "where"].contains(method) else { return nil }
			result.tables = receiver.tables
		default: return nil
		}
		return result.keys.isEmpty && result.tables.isEmpty && !result.wantsTable && !result.wantsService ? nil : result
	}

	/// The method whose arguments these are, in lowercase, and what it is called on.
	mutating func called(by list: Int, before token: Int) -> (method: String, receiver: PHPType)? {
		guard let at = chain.firstIndex(of: list), at > 0, tree.nodes[chain[at - 1]].kind == .methodCall else { return nil }
		let children = tree.children(of: chain[at - 1])
		guard children.count > 1 else { return nil }
		return (tree.text(of: children[1]).lowercased(), type(of: children[0], before: Int(tree.nodes[children[0]].firstToken)))
	}
}
