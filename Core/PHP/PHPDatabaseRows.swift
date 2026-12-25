import Foundation

/// Where the rows of `Nette\Database` come from: `table('users')` or a statement.
nonisolated public struct PHPRowSource: Equatable, Sendable {
	struct Column: Equatable, Sendable {
		var name: String
		/// The column of a table it is read from, nil for an expression.
		var source: String?
		/// Its table, nil when the statement does not say.
		var table: String?
	}

	/// `$this->users->find()`: the method of the class, or of what its property holds.
	struct Call: Equatable, Sendable {
		var property: String?
		var method: String
	}

	/// The rows are those of another method, which only the index tells.
	var call: Call?
	/// The tables all of whose columns are in a row.
	var tables: [String] = []
	/// Columns listed one by one.
	var columns: [Column] = []
	/// The tables a column with no table may be from.
	var read: [String] = []

	init(table: String) { tables = [table] }

	init(call: Call) { self.call = call }

	/// What a SELECT gives, nil for anything else.
	init?(statement sql: [UInt8]) {
		guard let all = SQLCompletion.tokenize(sql, caret: -1, mysql: true) else { return nil }
		// Only the statement itself, without what is inside of brackets.
		var depth = 0
		let tokens = all.filter { token in
			if token.isSymbol(")") { depth -= 1 }
			defer { if token.isSymbol("(") { depth += 1 } }
			return depth == 0
		}
		guard tokens.first?.isWord(["select"]) == true else { return nil }
		func isHole(_ token: SQLCompletion.Token) -> Bool { sql[token.range.lowerBound] == EmbeddedSQL.hole }
		/// A part of the name is known only when the program runs.
		func isPartial(_ token: SQLCompletion.Token) -> Bool {
			token.range.lowerBound > 0 && sql[token.range.lowerBound - 1] == EmbeddedSQL.hole
				|| token.range.upperBound < sql.count && sql[token.range.upperBound] == EmbeddedSQL.hole
		}
		// The rows of a UNION have the columns of its first part.
		let end = tokens.firstIndex { $0.isWord(["union", "except", "intersect"]) } ?? tokens.count
		let from = tokens[..<end].firstIndex { $0.isWord(["from"]) } ?? end
		let references = SQLCompletion.placedReferences(Array(tokens[from..<end])).filter { !isPartial(tokens[from + $0.token]) }.map(\.reference)
		func table(_ qualifier: String) -> String? {
			let lowered = qualifier.lowercased()
			return (references.first { $0.alias?.lowercased() == lowered } ?? references.first { $0.alias == nil && $0.name.lowercased() == lowered })?.written
		}
		read = PHPType.unique(references.map(\.written))
		var first = 1
		while first < from, tokens[first].isWord(["distinct", "all", "distinctrow", "straight_join", "sql_calc_found_rows"]) { first += 1 }
		for item in tokens[min(first, from)..<from].split(whereSeparator: { $0.isSymbol(",") }) {
			guard let last = item.last, !isHole(last), !isPartial(last) else { continue }
			if last.isSymbol("*") {
				if item.count == 1 { tables += read } else if item.count > 2, item[item.endIndex - 2].isSymbol("."), let one = table(item[item.endIndex - 3].name) { tables.append(one) }
				continue
			}
			guard let column = Self.column(item, table: table) else { continue }
			columns.append(column)
		}
		tables = PHPType.unique(tables)
		if tables.isEmpty, columns.isEmpty { return nil }
	}

	/// The names a list like `id, author.name AS author` adds to a selection of a table.
	mutating func select(_ list: [UInt8]) {
		guard let added = Self(statement: Array("SELECT ".utf8) + list) else { return }
		columns += added.columns.filter { column in !columns.contains { $0.name == column.name } }
	}

	/// `name`, `u.name`, `… AS name` or `COUNT(*) name`.
	private static func column(_ item: ArraySlice<SQLCompletion.Token>, table: (String) -> String?) -> Column? {
		guard let last = item.last, last.kind == .quoted || last.kind == .word && last.name.utf8.first?.isASCIIDigit != true else { return nil }
		func plain(_ item: ArraySlice<SQLCompletion.Token>) -> Column? {
			// `name`, `table.name`, `schema.table.name`
			guard item.count % 2 == 1, item.count <= 5, let last = item.last, last.kind == .word || last.kind == .quoted,
			      item.enumerated().allSatisfy({ $0.offset % 2 == 0 ? $0.element.kind == .word || $0.element.kind == .quoted : $0.element.isSymbol(".") }) else { return nil }
			guard item.count > 1 else { return Column(name: last.name, source: last.name) }
			let table = table(item[item.endIndex - 3].name)
			// The table is written, but not one that is known.
			return Column(name: last.name, source: table == nil ? nil : last.name, table: table)
		}
		if let column = plain(item) { return last.isWord(constants) ? nil : column }
		guard item.count > 1 else { return nil }
		let previous = item[item.endIndex - 2]
		var value = item.dropLast()
		if previous.isWord(["as"]) {
			value = value.dropLast()
		} else {
			guard !last.isWord(constants), previous.isSymbol(")") || previous.kind != .symbol && !previous.isWord(operators) else { return nil }
		}
		let source = plain(value)
		return Column(name: last.name, source: source?.source, table: source?.table)
	}

	private static let constants: Set<String> = ["end", "false", "null", "true", "unknown", "current_date", "current_time", "current_timestamp"]
	private static let operators: Set<String> = ["and", "binary", "case", "collate", "div", "else", "in", "interval", "is", "like", "mod", "not", "or", "regexp", "then", "when", "xor"]
}

nonisolated private extension SQLCompletion.TableReference {
	var written: String { (schema.map { $0 + "." } ?? "") + name }
}

/// The tables of the open connection, for the types of columns and for rows that others refer to.
nonisolated struct PHPDatabase: Sendable {
	private struct Table: Sendable {
		var structure: TableStructure
		/// Columns that refer to it, with their tables.
		var referring: [(table: SchemaTable, column: String)] = []
	}

	private var tables: [String: Table] = [:]
	private let isMySQL: Bool

	init(_ structures: [TableStructure], dialect: SQLStatements.Dialect) {
		isMySQL = dialect == .mysql
		for one in structures {
			tables[one.table.displayName.lowercased()] = Table(structure: one)
		}
		for one in structures {
			for (column, target) in Self.references(one) { tables[target.lowercased()]?.referring.append((one.table, column)) }
		}
		// Also without the schema, unless a table of that name is there already.
		for one in structures where one.table.schema != nil && tables[one.table.name.lowercased()] == nil {
			tables[one.table.name.lowercased()] = tables[one.table.displayName.lowercased()]
		}
	}

	/// Keys of more columns say nothing about one of them.
	private static func references(_ structure: TableStructure) -> [(column: String, target: String)] {
		structure.keys.compactMap { key in key.columns.count == 1 ? (key.columns[0], key.target) : nil }
	}

	func column(_ name: String, of table: String) -> SchemaColumn? {
		tables[table.lowercased()]?.structure.columns.first { $0.name == name }
	}

	/// The table that `$row->author` and `$row->ref('author')` lead to: the first key whose column has that in its name.
	func reference(_ key: String, from table: String) -> (column: String, table: String)? {
		guard !key.isEmpty, let table = tables[table.lowercased()] else { return nil }
		return Self.references(table.structure).first { $0.column.range(of: key, options: .caseInsensitive) != nil }.map { ($0.column, $0.target) }
	}

	/// The table a column refers to.
	func target(of column: String, in table: String) -> String? {
		tables[table.lowercased()].flatMap { Self.references($0.structure).first { $0.column == column }?.target }
	}

	/// Names under which rows of the table lead to others: `author` for `author_id`.
	func references(from table: String) -> [(name: String, table: String)] {
		guard let own = tables[table.lowercased()] else { return [] }
		var result: [(name: String, table: String)] = []
		for (column, target) in Self.references(own.structure) {
			guard let name = Self.withoutID(column), self.column(name, of: table) == nil, reference(name, from: table)?.column == column,
			      !result.contains(where: { $0.name == name }) else { continue }
			result.append((name, target))
		}
		return result
	}

	private static func withoutID(_ column: String) -> String? {
		let lowered = column.lowercased()
		let name = lowered.hasSuffix("_id") ? column.dropLast(3) : column.hasSuffix("Id") ? column.dropLast(2) : lowered.hasPrefix("id_") ? column.dropFirst(3) : ""
		return name.isEmpty ? nil : String(name)
	}

	/// What `related()` of a row of the table takes: `books`, or `books.author_id` when more columns lead there.
	func related(to table: String) -> [(name: String, column: String)] {
		let referring = tables[table.lowercased()]?.referring ?? []
		return referring.map { one in
			let isOnly = referring.filter { $0.table == one.table }.count == 1
			return (isOnly ? one.table.name : one.table.name + "." + one.column, one.column)
		}
	}

	/// The table of `related('book')`, which may be only a part of its name.
	func related(_ key: String, to table: String) -> String? {
		let names = PHPType.unique((tables[table.lowercased()]?.referring ?? []).map(\.table.name))
		if let exact = names.first(where: { $0.lowercased() == key.lowercased() }) { return exact }
		let found = names.filter { $0.range(of: key, options: .caseInsensitive) != nil }
		return found.count == 1 ? found[0] : nil
	}

	/// The class of the values of a column. The others are plain values.
	func valueClass(of column: SchemaColumn) -> String? {
		// `timestamp(6) with time zone`, `datetime`
		let word = column.type.lowercased().prefix { $0.isLetter || $0.isNumber || $0 == "_" }
		if word == "time" { return isMySQL ? "DateInterval" : Self.dateClass }
		return word == "date" || word.hasPrefix("datetime") || word.hasPrefix("timestamp") || word.hasPrefix("smalldatetime") ? Self.dateClass : nil
	}

	private static let dateClass = "Nette\\Utils\\DateTime"
}

nonisolated extension PHPType {
	static let activeRow = "Nette\\Database\\Table\\ActiveRow"

	/// The sources of the rows in the type, not of selections.
	var rowSources: [(source: PHPRowSource, isActive: Bool)] {
		parts.compactMap { part in
			let name = part.name.lowercased()
			guard let source = part.rows, name == "nette\\database\\row" || name == Self.activeRow.lowercased() else { return nil }
			return (source, name != "nette\\database\\row")
		}
	}
}

nonisolated extension PHPDefinition {
	/// A column of a row, or the row it refers to.
	struct RowMember: Equatable {
		var table: String
		var column: SchemaColumn
		/// The table its value is from, for a reference the table of the row.
		var target: String?
		/// `$row->author`: the row and not the column `author_id`.
		var isReference = false
	}

	/// What `$row->name` or `$row['name']` is.
	func rowMembers(_ name: String, of type: PHPType) -> [RowMember] {
		guard let database else { return [] }
		var result: [RowMember] = []
		func add(_ member: RowMember) { if !result.contains(member) { result.append(member) } }
		for (source, isActive) in type.rowSources {
			let listed = source.columns.last { $0.name == name }
			if let listed, listed.source == nil { continue }
			let tables = listed.map { $0.table.map { [$0] } ?? source.read + source.tables } ?? source.tables
			var isColumn = false
			for table in tables {
				guard let column = database.column(listed?.source ?? name, of: table) else { continue }
				add(RowMember(table: table, column: column, target: database.target(of: column.name, in: table)))
				isColumn = true
				break
			}
			guard isActive, !isColumn, listed == nil else { continue }
			for table in tables {
				guard let found = database.reference(name, from: table), let column = database.column(found.column, of: table) else { continue }
				add(RowMember(table: table, column: column, target: found.table, isReference: true))
			}
		}
		return result
	}

	/// The type of a column of a row, or the row that its foreign key leads to.
	func rowType(_ name: String, of type: PHPType) -> PHPType {
		var result = PHPType()
		for member in rowMembers(name, of: type) {
			if member.isReference {
				result.add(PHPType(parts: [.init(name: PHPType.activeRow, rows: member.target.map(PHPRowSource.init(table:)))]))
			} else if let value = database?.valueClass(of: member.column) {
				result.add(PHPType(classes: [value]))
			}
		}
		return result
	}

	/// The rows a call of `Nette\Database` gives, else those of what it is called on.
	func rows(of node: Int, _ name: String, _ receiver: PHPType) -> PHPRowSource? {
		guard tree.nodes[node].kind == .methodCall else { return nil }
		let own = receiver.parts.lazy.compactMap(\.rows).first
		let arguments = tree.child(node, .argumentList).map { tree.children(of: $0) } ?? []
		guard let first = arguments.first else { return own }
		switch name.lowercased() {
		case "table":
			return tree.constantText(first).map(PHPRowSource.init(table:))
		case "ref":
			guard let key = key(first) else { return nil }
			// With a second argument the first one is the table.
			let target = arguments.count == 1 ? own?.tables.lazy.compactMap { database?.reference(key, from: $0)?.table }.first : nil
			return PHPRowSource(table: target ?? key)
		case "related":
			guard let key = key(first).map({ String($0.prefix { $0 != "." }) }) else { return nil }
			return PHPRowSource(table: own?.tables.lazy.compactMap { database?.related(key, to: $0) }.first ?? key)
		case "query", "fetch", "fetchall":
			return EmbeddedSQL.read(first, in: tree).flatMap { PHPRowSource(statement: $0.sql) } ?? own
		case "select":
			guard var own, let text = key(first) else { return own }
			own.select(Array(text.utf8))
			return own
		default:
			return own
		}
	}
}

// MARK: Descriptions

nonisolated extension PHPDefinition {
	/// The columns that the name at a place of `$row->name` or `$row['name']` stands for.
	static func rowMembers(at offset: Int, source: [UInt8], path: String, index: PHPIndex, database: PHPDatabase,
	                       bound: [String: [PHPIndex.Declaration]] = [:], given: [String: PHPType] = [:], unsaved: @escaping (String) -> [UInt8]? = { _ in nil }) -> [RowMember] {
		guard let (found, token) = prepared(at: offset, tree: PHPParser.parse(source), path: path, index: index, database: database, bound: bound, given: given, unsaved: unsaved) else { return [] }
		var finder = found
		return finder.rowMembers(before: token)
	}

	/// The table or column that the name at a place stands for: in a statement, a row or a string that `Nette\Database` reads.
	static func schemaName(at offset: Int, source: [UInt8], path: String, index: PHPIndex, database: PHPDatabase?, dialect: SQLStatements.Dialect,
	                       bound: [String: [PHPIndex.Declaration]] = [:], given: [String: PHPType] = [:], unsaved: @escaping (String) -> [UInt8]? = { _ in nil }) -> SQLCompletion.SchemaName? {
		let tree = PHPParser.parse(source)
		if let statement = EmbeddedSQL.at(offset, in: tree) {
			return SQLCompletion.schemaName(in: statement.sql, at: offset - statement.range.lowerBound, dialect: dialect)
		}
		guard let (found, token) = prepared(at: offset, tree: tree, path: path, index: index, database: database, bound: bound, given: given, unsaved: unsaved) else { return nil }
		var finder = found
		return finder.schemaName(before: token, at: offset)
	}

	/// The same for the name at a located token outside of statements.
	mutating func schemaName(before token: Int, at offset: Int) -> SQLCompletion.SchemaName? {
		if let member = rowMembers(before: token).first {
			if member.isReference { return member.target.map { .init(tables: [.init(written: $0)]) } }
			return .init(tables: [.init(written: member.table)], column: member.column.name)
		}
		return schemaName(inString: token, at: offset)
	}

	/// Ready to tell the types at the name at `offset`.
	private static func prepared(at offset: Int, tree: PHPSyntaxTree, path: String, index: PHPIndex, database: PHPDatabase?,
	                             bound: [String: [PHPIndex.Declaration]], given: [String: PHPType], unsaved: @escaping (String) -> [UInt8]?) -> (PHPDefinition, token: Int)? {
		var finder = PHPDefinition(index: index, path: path, unsaved: unsaved, tree: tree)
		finder.followsTraitUsers = true
		finder.database = database
		finder.bound = bound
		finder.given = given
		finder.parsed[path] = PHPSymbolCollector.symbols(in: finder.tree)
		let kinds: Set<PHPTokenKind> = [.ident, .name, .string]
		func find(_ isAt: (PHPToken) -> Bool) -> Int? { finder.tree.tokens.firstIndex { kinds.contains($0.kind) && isAt($0) } }
		guard let token = find({ Int($0.start) <= offset && offset < Int($0.end) }) ?? find({ Int($0.end) == offset }) else { return nil }
		finder.readScope(before: token)
		finder.locate(token)
		return (finder, token)
	}

	private mutating func rowMembers(before token: Int) -> [RowMember] {
		guard let node = chain.last, chain.count > 1 else { return [] }
		let parent = chain[chain.count - 2], children = tree.children(of: parent)
		guard children.count > 1, children[1] == node else { return [] }
		let isProperty = tree.nodes[parent].kind == .propertyFetch
		guard isProperty || tree.nodes[parent].kind == .arrayAccess, let name = isProperty ? tree.text(of: node) : key(node) else { return [] }
		return rowMembers(name, of: type(of: children[0], before: token))
	}

	/// `table('users')`, `where('name', …)`, `insert(['name' => …])`.
	private mutating func schemaName(inString token: Int, at offset: Int) -> SQLCompletion.SchemaName? {
		let source = tree.source
		guard chain.count > 2, let node = chain.last, tree.nodes[node].kind == .literal else { return nil }
		var list = chain[chain.count - 2], isKey = false
		if tree.nodes[list].kind == .arrayElement, chain.count > 4, tree.children(of: list).first == node {
			list = chain[chain.count - 4]
			isKey = true
		}
		guard tree.nodes[list].kind == .argumentList, let at = chain.firstIndex(of: list), at > 0,
		      let (method, receiver) = called(by: list, before: token) else { return nil }
		let isFirst = tree.children(of: list).first == node
		if !isKey, isFirst, ["table", "ref", "related"].contains(method) {
			guard receiver.parts.contains(where: { $0.name.lowercased().hasPrefix("nette\\database\\") }) else { return nil }
			return rows(of: chain[at - 1], method, receiver)?.tables.first.map { .init(tables: [.init(written: $0)]) }
		}
		guard isKey ? ["insert", "update", "where"].contains(method) : PHPStringContext.takesColumns(method) && (isFirst || method == "fetchpairs") else { return nil }
		var start = offset, end = offset
		while start > 0, PHPCompletion.isWord(source[start - 1]) { start -= 1 }
		while end < source.count, PHPCompletion.isWord(source[end]) { end += 1 }
		let database = database
		func table(_ key: String) -> String { receiver.tables.lazy.compactMap { database?.reference(key, from: $0)?.table }.first ?? key }
		let name = String(decoding: source[start..<end], as: UTF8.self)
		guard !name.isEmpty else { return nil }
		let dot = UInt8(ascii: ".")
		// `author.born` is a column of the table that `author_id` refers to.
		if end < source.count, source[end] == dot { return .init(tables: [.init(written: table(name))]) }
		guard start > 0, source[start - 1] == dot else { return .init(tables: receiver.tables.map { .init(written: $0) }, column: name) }
		var before = start - 1
		while before > 0, PHPCompletion.isWord(source[before - 1]) { before -= 1 }
		return .init(tables: [.init(written: table(String(decoding: source[before..<(start - 1)], as: UTF8.self)))], column: name)
	}
}

nonisolated extension PHPHover {
	/// `author_id int NOT NULL`, the table and what the column refers to.
	static func markup(for members: [PHPDefinition.RowMember]) -> Markup? {
		var blocks: [MarkupBlock] = []
		for member in members.prefix(3) {
			blocks += SchemaDescription.column(member.column, of: member.table, target: member.target)
		}
		return blocks.isEmpty ? nil : Markup(blocks: blocks)
	}
}
