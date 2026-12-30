import Foundation

/// Applies statements that change tables to what the earlier ones left.
nonisolated struct MigrationReader {
	typealias Token = SQLCompletion.Token

	struct Column {
		var column: SchemaColumn
		var place: MigrationSchema.Place
	}

	struct Key {
		var name: String?
		var key: TableStructure.ForeignKey
	}

	struct Table {
		var table: SchemaTable
		var place: MigrationSchema.Place
		var columns: [Column] = []
		var keys: [Key] = []
		/// It may have other columns.
		var isUncertain = false
		/// A foreign key was dropped by a name that is not known, so some of `keys` may be gone.
		var hasUncertainKeys = false

		/// A key of columns that are not listed.
		var hasUnknownKey: Bool { keys.contains { $0.key.columns.contains { index(of: $0) == nil } } }

		func index(of column: String) -> Int? { columns.firstIndex { $0.column.name.caseInsensitiveCompare(column) == .orderedSame } }
	}

	let dialect: SQLStatements.Dialect
	/// By their names in lowercase.
	private(set) var tables: [String: Table] = [:]
	private(set) var views: [String: Table] = [:]
	private(set) var isComplete = true
	/// Code that was not read may have changed any table.
	private(set) var isUnclear = false
	/// Tables that end with the connection.
	private var temporary: Set<String> = []

	private var sql: [UInt8] = []
	private var start = 0
	private var path = ""

	init(dialect: SQLStatements.Dialect) { self.dialect = dialect }

	/// Words of table options and of changes that leave columns as they are.
	private static let harmless: Set<String> = [
		"algorithm", "attach", "auto_increment", "avg_row_length", "charset", "check", "checksum", "cluster", "collate", "comment", "convert", "default", "detach",
		"disable", "enable", "engine", "force", "import", "discard", "key_block_size", "lock", "max_rows", "min_rows", "no", "nowait", "optimize", "order", "owner",
		"pack_keys", "page_compressed", "partition", "rebuild", "remove", "reorganize", "repair", "replica", "reset", "row_format", "set", "stats_persistent",
		"truncate", "validate", "wait", "without",
	]
	/// Words that start an item of a table which is no column.
	private var items: Set<String> {
		var words: Set<String> = ["constraint", "primary", "unique", "foreign", "check", "exclude", "like"]
		if dialect == .mysql { words.formUnion(["key", "index", "fulltext", "spatial", "period"]) }
		return words
	}
	/// Words that end the type of a column.
	private static let attributes: Set<String> = [
		"not", "null", "default", "primary", "unique", "key", "auto_increment", "autoincrement", "comment", "collate", "references", "check", "constraint",
		"generated", "as", "on", "first", "after", "virtual", "stored", "persistent", "invisible", "visible", "charset", "storage", "compression", "using",
		"identity", "deferrable", "initially",
	]

	mutating func read(_ statement: [UInt8], at start: Int, of path: String) {
		sql = Self.uncovered(statement)
		(self.start, self.path) = (start, path)
		let first = SQLStatements.keyword(of: String(decoding: sql, as: UTF8.self))
		guard ["create", "alter", "drop", "rename", "do", "prepare", "execute", "call", "exec"].contains(first) else { return }
		guard let tokens = SQLCompletion.tokenize(sql, caret: -1, mysql: dialect == .mysql) else { return }
		var list = Words(tokens.last?.isSymbol(";") == true ? tokens.dropLast() : tokens[...])
		_ = list.next()
		switch first {
		case "create": create(&list)
		case "alter": alter(&list)
		case "drop": drop(&list)
		case "rename":
			guard list.skip("table") || list.skip("tables") else { return }
			for var item in list.items() {
				if let old = name(&item), item.skip("to"), let new = name(&item) { rename(old, to: new) }
			}
		case "do" where !Self.mentionsTables(sql): break
		default: isUnclear = true
		}
	}

	/// Whether code in a string might change tables.
	private static func mentionsTables(_ sql: [UInt8]) -> Bool {
		let text = String(decoding: sql, as: UTF8.self).lowercased()
		return ["alter", "create", "drop", "rename", "execute"].contains { text.contains($0) }
	}

	/// `/*!50001 CREATE VIEW … */` holds SQL that the server runs. Every byte keeps its place.
	private static func uncovered(_ sql: [UInt8]) -> [UInt8] {
		guard sql.contains(33), let first = sql.indices.dropLast(2).first(where: { sql[$0] == 47 && sql[$0 + 1] == 42 && sql[$0 + 2] == 33 }) else { return sql }
		var result = sql, i = first
		var isInside = false
		while i + 1 < result.count {
			if !isInside, i + 2 < result.count, result[i] == 47, result[i + 1] == 42, result[i + 2] == 33 {
				isInside = true
				var end = i + 3
				while end < result.count, (48...57).contains(result[end]) { end += 1 }
				for at in i..<end { result[at] = 32 }
				i = end
			} else if isInside, result[i] == 42, result[i + 1] == 47 {
				(result[i], result[i + 1]) = (32, 32)
				isInside = false
				i += 2
			} else {
				i += 1
			}
		}
		return result
	}

	// MARK: Statements

	private mutating func create(_ list: inout Words) {
		var isTemporary = false, isView = false
		// `OR REPLACE`, `DEFINER = root@localhost`, `UNLOGGED`
		while let word = list.next() {
			if word.isWord(["index"]) { return index(&list) }
			if word.isWord(["temporary", "temp"]) { isTemporary = true }
			if word.isWord(["trigger", "function", "procedure", "event", "type", "sequence", "database", "schema", "extension", "policy", "rule", "user", "role", "domain", "server"]) { return }
			if word.isWord(["view"]) { isView = true }
			if isView || word.isWord(["table"]) { break }
		}
		let isOptional = list.skip("if", "not", "exists")
		guard let token = list.first, let name = name(&list) else { return }
		let key = name.displayName.lowercased()
		var table = Table(table: SchemaTable(name: name.name, isView: isView, schema: name.schema), place: place(token))
		if isTemporary { temporary.insert(key); return }
		temporary.remove(key)
		if isView { views[key] = table; return }
		if isOptional, tables[key] != nil { return }
		if list.first?.isSymbol("(") == true, let inside = list.group() {
			for item in inside.items() { add(item, to: &table) }
		} else if list.first?.isWord(["like"]) == true {
			add(list, to: &table)
		} else if list.skip("partition", "of"), let parent = self.name(&list) {
			copy(parent, to: &table)
			return tables[key] = table
		}
		// `AS SELECT` adds the columns of its result, `INHERITS` those of other tables.
		if list.contains(["select", "inherits"]) { table.isUncertain = true }
		if table.columns.isEmpty { table.isUncertain = true }
		tables[key] = table
	}

	/// An index changes no column, but one of a column that is not known tells that the table has others.
	private mutating func index(_ list: inout Words) {
		while let word = list.next(), !word.isWord(["on"]) {}
		_ = list.skip("only")
		guard let key = name(&list)?.displayName.lowercased() else { return }
		if list.names().contains(where: { tables[key]?.index(of: $0) == nil }) { tables[key]?.isUncertain = true }
	}

	private mutating func drop(_ list: inout Words) {
		_ = list.skip("temporary")
		_ = list.skip("materialized")
		let isView = list.skip("view")
		guard isView || list.skip("table") || list.skip("tables") else { return }
		_ = list.skip("if", "exists")
		for var item in list.items() {
			guard let name = name(&item)?.displayName.lowercased() else { continue }
			if temporary.remove(name) != nil { continue }
			if isView { views[name] = nil; continue }
			// Keys to it stay, another table may get its name.
			tables[name] = nil
		}
	}

	private mutating func alter(_ list: inout Words) {
		while list.skip("online") || list.skip("ignore") || list.skip("offline") {}
		if list.skip("view") || list.skip("materialized"), list.contains(["rename"]) { isComplete = false }
		guard list.skip("table") else { return }
		_ = list.skip("if", "exists")
		_ = list.skip("only")
		guard let token = list.first, let name = name(&list) else { return }
		var key = name.displayName.lowercased()
		if temporary.contains(key) || views[key] != nil { return }
		var table = tables[key] ?? Table(table: SchemaTable(name: name.name, schema: name.schema), place: place(token), isUncertain: true)
		if tables[key] == nil { isComplete = false }
		for item in list.items() {
			var words = item
			defer { if table.hasUnknownKey { table.isUncertain = true } }
			// Written over the whole table before another name is given to it.
			if let new = apply(&words, to: &table) {
				tables[key] = table
				rename(name, to: new)
				key = new.displayName.lowercased()
				guard let renamed = tables[key] else { return }
				table = renamed
			}
		}
		tables[key] = table
	}

	private mutating func rename(_ old: SchemaTable, to new: SchemaTable) {
		let from = old.displayName.lowercased(), to = new.displayName.lowercased()
		if temporary.remove(from) != nil { temporary.insert(to); return }
		if let view = views.removeValue(forKey: from) {
			views[to] = Table(table: SchemaTable(name: new.name, isView: true, schema: new.schema), place: view.place)
			return
		}
		guard var table = tables.removeValue(forKey: from) else { isComplete = false; return }
		table.table = SchemaTable(name: new.name, schema: new.schema)
		tables[to] = table
		for key in tables.keys {
			for at in tables[key]?.keys.indices ?? 0..<0 where tables[key]?.keys[at].key.target.lowercased() == from {
				guard let known = tables[key]?.keys[at].key else { continue }
				tables[key]?.keys[at].key = .init(columns: known.columns, target: new.displayName, targetColumns: known.targetColumns)
			}
		}
	}

	// MARK: Changes of a table

	/// One of the changes of `ALTER TABLE`. Returns the new name of the table.
	private mutating func apply(_ words: inout Words, to table: inout Table) -> SchemaTable? {
		guard let action = words.next() else { return nil }
		switch action.kind == .word ? action.name.lowercased() : "" {
		case "add":
			if words.first?.isWord(["partition", "system"]) == true { break }
			let isColumn = words.skip("column"), isOptional = words.skip("if", "not", "exists")
			if words.first?.isSymbol("(") == true, let inside = words.group() {
				for item in inside.items() { add(item, to: &table) }
			} else if isColumn {
				addColumn(words, to: &table, isOptional: isOptional)
			} else {
				add(words, to: &table, isOptional: isOptional)
			}
		case "modify":
			_ = words.skip("column")
			let isOptional = words.skip("if", "exists")
			guard let token = words.first, words.isName else { return nil }
			redefine(token.name, words, of: &table, isOptional: isOptional)
		case "change":
			_ = words.skip("column")
			let isOptional = words.skip("if", "exists")
			guard words.isName, let old = words.next() else { return nil }
			redefine(old.name, words, of: &table, isOptional: isOptional)
		case "drop": drop(words, from: &table)
		case "rename": return rename(words, in: &table)
		case "alter": alterColumn(words, of: &table)
		case "set" where words.first?.isWord(["schema"]) == true:
			table.isUncertain = true
			isComplete = false
		case let word where Self.harmless.contains(word): break
		default: table.isUncertain = true
		}
		return nil
	}

	private mutating func rename(_ list: Words, in table: inout Table) -> SchemaTable? {
		var words = list
		if words.first?.isWord(["index", "key", "constraint"]) == true { return nil }
		let isColumn = words.skip("column")
		if !isColumn {
			if words.skip("to") || words.skip("as") || words.skip("=") || words.count == 1 {
				// A new name without a schema stays in the one of the table.
				return name(&words).map { SchemaTable(name: $0.name, schema: $0.schema ?? table.table.schema) }
			}
		}
		guard let old = words.next(), words.skip("to"), let new = words.first else { return nil }
		guard let at = table.index(of: old.name) else { table.isUncertain = true; return nil }
		let column = table.columns[at].column
		table.columns[at] = Column(column: SchemaColumn(name: new.name, type: column.type, notNull: column.notNull, primaryKey: column.primaryKey), place: place(new))
		renameInKeys(old.name, to: new.name, of: &table)
		return nil
	}

	private mutating func drop(_ list: Words, from table: inout Table) {
		var words = list
		let isColumn = words.skip("column")
		if !isColumn {
			if words.skip("primary") {
				for at in table.columns.indices { table.columns[at].column = table.columns[at].column.with(primaryKey: false) }
				return
			}
			let isForeign = words.skip("foreign", "key")
			if isForeign || words.skip("constraint") {
				_ = words.skip("if", "exists")
				guard let name = words.first?.name else { return }
				let count = table.keys.count
				table.keys.removeAll { $0.name?.caseInsensitiveCompare(name) == .orderedSame }
				if count == table.keys.count { table.hasUncertainKeys = true }
				return
			}
			if words.count > 1, words.first?.isWord(["index", "key", "check", "partition", "period", "system"]) == true { return }
		}
		let isOptional = words.skip("if", "exists")
		guard let name = words.first?.name, words.isName else { return }
		guard let at = table.index(of: name) else { table.isUncertain = table.isUncertain || !isOptional; return }
		table.columns.remove(at: at)
		table.keys.removeAll { $0.key.columns.contains { $0.caseInsensitiveCompare(name) == .orderedSame } }
	}

	/// `ALTER COLUMN x TYPE text`, `SET NOT NULL` and others.
	private mutating func alterColumn(_ list: Words, of table: inout Table) {
		var words = list
		if words.first?.isWord(["index", "constraint", "check"]) == true, words.count > 1 { return }
		_ = words.skip("column")
		_ = words.skip("if", "exists")
		guard words.isName, let token = words.next() else { return }
		guard let at = table.index(of: token.name) else { return }
		let old = table.columns[at].column
		if words.skip("type") || words.skip("set", "data", "type") {
			table.columns[at] = Column(column: SchemaColumn(name: old.name, type: type(&words), notNull: old.notNull, primaryKey: old.primaryKey), place: place(token))
		} else if words.skip("set", "not", "null") {
			table.columns[at].column = old.with(notNull: true)
		} else if words.skip("drop", "not", "null") {
			table.columns[at].column = old.with(notNull: false)
		}
	}

	/// A column or another item between the parentheses of a table.
	private mutating func add(_ list: Words, to table: inout Table, isOptional: Bool = false) {
		var words = list
		guard let first = words.first else { return }
		guard first.isWord(items) else { return addColumn(words, to: &table, isOptional: isOptional) }
		if words.skip("like") {
			if let other = name(&words) { copy(other, to: &table) }
			return
		}
		var name: String?
		if words.skip("constraint"), words.first?.isWord(["primary", "unique", "foreign", "check", "exclude"]) != true { name = words.next()?.name }
		if words.skip("primary") {
			for column in words.names() {
				guard let at = table.index(of: column) else { continue }
				table.columns[at].column = table.columns[at].column.with(notNull: dialect == .sqlite ? nil : true, primaryKey: true)
			}
		} else if words.skip("foreign", "key") {
			_ = words.skip("if", "not", "exists")
			if words.first?.isSymbol("(") == false { name = name ?? words.next()?.name }
			let columns = words.names()
			guard !columns.isEmpty, words.skip("references") else { return }
			refer(columns, name, &words, &table)
		}
	}

	private mutating func refer(_ columns: [String], _ name: String?, _ words: inout Words, _ table: inout Table) {
		guard let target = self.name(&words) else { return }
		let own = table.table.name.lowercased()
		let given = name ?? (dialect == .mysql ? "\(own)_ibfk_\(table.keys.count + 1)" : ([own] + columns).joined(separator: "_") + "_fkey")
		let targets = words.first?.isSymbol("(") == true ? words.names() : []
		// The name as the table is created with.
		let known = target.displayName.lowercased() == table.table.displayName.lowercased() ? table.table : tables[target.displayName.lowercased()]?.table
		table.keys.append(Key(name: given, key: .init(columns: columns, target: (known ?? target).displayName, targetColumns: targets)))
	}

	private mutating func addColumn(_ list: Words, to table: inout Table, isOptional: Bool) {
		var words = list
		guard words.isName, let token = words.next() else { table.isUncertain = true; return }
		if let at = table.index(of: token.name) {
			// Only possible when an earlier change was not understood.
			if isOptional { return }
			table.columns.remove(at: at)
		}
		let (column, position) = define(token, &words, of: &table)
		insert(column, position, into: &table)
	}

	/// `MODIFY` and `CHANGE`: the whole definition anew, the key stays.
	private mutating func redefine(_ old: String, _ list: Words, of table: inout Table, isOptional: Bool) {
		var words = list
		guard words.isName, let token = words.next() else { table.isUncertain = true; return }
		guard let at = table.index(of: old) else { table.isUncertain = table.isUncertain || !isOptional; return }
		let known = table.columns.remove(at: at)
		var (column, position) = define(token, &words, of: &table)
		if known.column.primaryKey { column.column = column.column.with(notNull: true, primaryKey: true) }
		if old != token.name { renameInKeys(old, to: token.name, of: &table) }
		if position == nil { table.columns.insert(column, at: at) } else { insert(column, position, into: &table) }
	}

	private func insert(_ column: Column, _ position: Position?, into table: inout Table) {
		switch position {
		case .first: table.columns.insert(column, at: 0)
		case .after(let name): table.columns.insert(column, at: table.index(of: name).map { $0 + 1 } ?? table.columns.count)
		case nil: table.columns.append(column)
		}
	}

	private enum Position { case first, after(String) }

	/// What follows the name of a column.
	private mutating func define(_ name: Token, _ words: inout Words, of table: inout Table) -> (Column, Position?) {
		let type = type(&words)
		var isPrimary = false, notNull = false
		var position: Position?
		while let word = words.first {
			if word.isSymbol("(") { _ = words.group(); continue }
			if words.skip("not", "null") { notNull = true; continue }
			if words.skip("primary") { isPrimary = true; continue }
			_ = words.next()
			if word.isWord(["auto_increment", "identity"]) {
				// The server makes these NOT NULL by itself.
				notNull = true
			} else if word.isWord(["references"]) {
				refer([name.name], nil, &words, &table)
			} else if word.isWord(["first"]), words.isEmpty {
				position = .first
			} else if word.isWord(["after"]), let other = words.first, words.count == 1 {
				position = .after(other.name)
			}
		}
		let isSerial = type.hasSuffix("serial")
		let column = SchemaColumn(name: name.name, type: type, notNull: notNull || isSerial || isPrimary && dialect != .sqlite, primaryKey: isPrimary)
		return (Column(column: column, place: place(name)), position)
	}

	/// `int(10) unsigned`, `enum('a','B')`, `character varying(20)`
	private func type(_ words: inout Words) -> String {
		var parts = "", end = -1
		while let word = words.first {
			if word.isWord(Self.attributes) || word.isWord(["character"]) && words.followed(by: "set") { break }
			var tokens = [word]
			if word.isSymbol("("), let group = words.groupTokens() { tokens = group } else { _ = words.next() }
			for token in tokens {
				if end >= 0, token.range.lowerBound > end, !token.isSymbol(")"), !token.isSymbol(","), !parts.hasSuffix("("), !parts.hasSuffix(","), !token.isSymbol("(") { parts += " " }
				let text = String(decoding: sql[token.range], as: UTF8.self)
				parts += token.kind == .word ? text.lowercased() : text
				end = token.range.upperBound
			}
		}
		return parts
	}

	private mutating func copy(_ other: SchemaTable, to table: inout Table) {
		guard let source = tables[other.displayName.lowercased()] else { table.isUncertain = true; return }
		table.columns += source.columns
		if source.isUncertain { table.isUncertain = true }
	}

	private mutating func renameInKeys(_ old: String, to new: String, of table: inout Table) {
		func renamed(_ names: [String]) -> [String] { names.map { $0.caseInsensitiveCompare(old) == .orderedSame ? new : $0 } }
		let own = table.table.displayName.lowercased()
		for at in table.keys.indices {
			let key = table.keys[at].key
			table.keys[at].key = .init(columns: renamed(key.columns), target: key.target, targetColumns: key.target.lowercased() == own ? renamed(key.targetColumns) : key.targetColumns)
		}
		for name in tables.keys where name != own {
			for at in tables[name]?.keys.indices ?? 0..<0 {
				guard let key = tables[name]?.keys[at].key, key.target.lowercased() == own else { continue }
				tables[name]?.keys[at].key = .init(columns: key.columns, target: key.target, targetColumns: renamed(key.targetColumns))
			}
		}
	}

	// MARK: Names

	/// A table, with its schema only where a server of PostgreSQL would show it.
	private func name(_ words: inout Words) -> SchemaTable? {
		guard words.isName, var name = words.next()?.name else { return nil }
		var schema: String?
		while words.first?.isSymbol(".") == true {
			_ = words.next()
			guard words.isName, let next = words.next() else { return nil }
			(schema, name) = (name, next.name)
		}
		return SchemaTable(name: name, schema: dialect == .postgresql && schema?.lowercased() != "public" ? schema : nil)
	}

	private func place(_ token: Token) -> MigrationSchema.Place {
		// A quote that is just being written has no end.
		let quote = token.kind == .quoted && token.range.count > 1 ? 1 : 0
		return .init(path: path, range: start + token.range.lowerBound + quote..<start + token.range.upperBound - quote)
	}
}

nonisolated private extension SchemaColumn {
	func with(notNull: Bool? = nil, primaryKey: Bool? = nil) -> SchemaColumn {
		SchemaColumn(name: name, type: type, notNull: notNull ?? self.notNull, primaryKey: primaryKey ?? self.primaryKey)
	}
}

/// Tokens read from the start.
nonisolated private struct Words {
	private var tokens: ArraySlice<SQLCompletion.Token>

	init(_ tokens: ArraySlice<SQLCompletion.Token>) { self.tokens = tokens }

	var first: SQLCompletion.Token? { tokens.first }
	var isEmpty: Bool { tokens.isEmpty }
	var count: Int { tokens.count }
	var isName: Bool { tokens.first.map { $0.kind == .word || $0.kind == .quoted } ?? false }

	mutating func next() -> SQLCompletion.Token? { tokens.popFirst() }

	/// Steps over words or a symbol that follow in this order.
	mutating func skip(_ words: String...) -> Bool {
		guard tokens.count >= words.count, zip(tokens, words).allSatisfy({ $0.isWord([$1]) || $0.isSymbol($1) }) else { return false }
		tokens = tokens.dropFirst(words.count)
		return true
	}

	func followed(by word: String) -> Bool { tokens.dropFirst().first?.isWord([word]) == true }

	func contains(_ words: Set<String>) -> Bool { tokens.contains { $0.isWord(words) } }

	/// Parentheses with what they hold.
	mutating func groupTokens() -> [SQLCompletion.Token]? {
		guard first?.isSymbol("(") == true else { return nil }
		var depth = 0
		for at in tokens.indices {
			if tokens[at].isSymbol("(") { depth += 1 }
			if tokens[at].isSymbol(")") { depth -= 1 }
			guard depth == 0 else { continue }
			let found = Array(tokens[...at])
			tokens = tokens[(at + 1)...]
			return found
		}
		return nil
	}

	mutating func group() -> Words? { groupTokens().map { Words($0.dropFirst().dropLast()) } }

	/// The names of a list in parentheses, `(a, b(10) DESC)`, not its expressions.
	mutating func names() -> [String] {
		while let first, !first.isSymbol("(") { _ = next() }
		return group()?.items().compactMap { $0.isColumn ? $0.first?.name : nil } ?? []
	}

	/// `a`, `a DESC`, `a(10)`
	private var isColumn: Bool {
		guard isName, let second = tokens.dropFirst().first else { return isName }
		return !second.isSymbol("(") && second.kind != .symbol || tokens.count > 2 && second.isSymbol("(") && tokens.dropFirst(2).first?.name.allSatisfy(\.isNumber) == true
	}

	/// Parts between commas outside of parentheses.
	func items() -> [Words] {
		var result: [Words] = [], depth = 0, start = tokens.startIndex
		for at in tokens.indices {
			if tokens[at].isSymbol("(") { depth += 1 }
			if tokens[at].isSymbol(")") { depth -= 1 }
			if depth == 0, tokens[at].isSymbol(",") {
				result.append(Words(tokens[start..<at]))
				start = at + 1
			}
		}
		return (result + [Words(tokens[start...])]).filter { !$0.isEmpty }
	}
}
