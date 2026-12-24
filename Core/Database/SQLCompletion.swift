import Foundation

/// Proposals for the word at the caret of an SQL statement: tables after FROM and JOIN, the
/// columns of a table or alias after a dot, else the columns of the tables of the statement,
/// the tables and the keywords. Offsets are UTF-8.
nonisolated public enum SQLCompletion {
	public struct TableReference: Equatable, Sendable {
		public var schema: String?
		public var name: String
		public var alias: String?

		init(schema: String?, name: String, alias: String?) {
			(self.schema, self.name, self.alias) = (schema, name, alias)
		}

		/// `users` or `public.users`.
		init(written: String) {
			let parts = written.split(separator: ".", maxSplits: 1).map(String.init)
			self.init(schema: parts.count > 1 ? parts[0] : nil, name: parts.last ?? "", alias: nil)
		}
	}

	public struct Analysis: Equatable, Sendable {
		/// The part of the word before the caret.
		public var prefix = ""
		/// `x` of `x.|`, a table, an alias or a schema.
		public var qualifier: String?
		/// A table name is expected here (after FROM, JOIN, INTO, UPDATE).
		public var wantsTable = false
		/// The tables the whole statement reads or writes, also those after the caret.
		public var references: [TableReference] = []
	}

	public struct Proposal: Equatable, Sendable {
		public enum Kind: Sendable { case column, table, keyword }
		public var label: String
		public var insertText: String
		public var detail: String?
		public var kind: Kind
	}

	/// nil inside a string or a comment.
	public static func analyze(_ sql: String, caret: Int, dialect: SQLStatements.Dialect) -> Analysis? {
		let bytes = Array(sql.utf8)
		guard caret >= 0, caret <= bytes.count else { return nil }
		let range = statementRange(bytes, caret: caret, dialect: dialect)
		let local = Array(bytes[range])
		guard let tokens = tokenize(local, caret: caret - range.lowerBound, mysql: dialect == .mysql) else { return nil }
		let at = caret - range.lowerBound
		var analysis = Analysis()
		var before = tokens.filter { $0.range.upperBound <= at }
		if let word = tokens.first(where: { $0.kind == .word && $0.range.lowerBound < at && at <= $0.range.upperBound }) {
			analysis.prefix = String(decoding: local[word.range.lowerBound..<at], as: UTF8.self)
			before = tokens.filter { $0.range.upperBound <= word.range.lowerBound }
		}
		analysis.references = references(tokens)
		if let last = before.last, last.isSymbol("."), before.count >= 2,
		   before[before.count - 2].kind == .word || before[before.count - 2].kind == .quoted {
			analysis.qualifier = before[before.count - 2].name
		} else {
			analysis.wantsTable = wantsTable(before)
		}
		return analysis
	}

	/// What to propose, with the columns of a table asked for only when needed.
	public static func proposals(for analysis: Analysis, tables: [SchemaTable], dialect: SQLStatements.Dialect,
	                             columns: (SchemaTable) async -> [SchemaColumn]) async -> [Proposal] {
		func find(_ reference: TableReference) -> SchemaTable? { table(reference, in: tables) }
		func tableProposals(_ list: [SchemaTable]) -> [Proposal] {
			list.map { table in
				let text = [table.schema, table.name].compactMap { $0 }.map { quote($0, dialect) }.joined(separator: ".")
				return Proposal(label: table.displayName, insertText: text, detail: table.isView ? "view" : nil, kind: .table)
			}
		}
		func columnProposals(_ table: SchemaTable) async -> [Proposal] {
			await columns(table).map {
				Proposal(label: $0.name, insertText: quote($0.name, dialect), detail: $0.type.isEmpty ? table.name : table.name + " · " + $0.type,
				         kind: .column)
			}
		}
		if let qualifier = analysis.qualifier {
			if let table = find(table(called: qualifier, in: analysis.references)) { return await columnProposals(table) }
			return tableProposals(tables.filter { $0.schema?.caseInsensitiveCompare(qualifier) == .orderedSame })
		}
		if analysis.wantsTable { return tableProposals(tables) }
		var result: [Proposal] = []
		var seen = Set<String>()
		for table in analysis.references.compactMap(find).prefix(8) {
			for column in await columnProposals(table) where seen.insert(column.label).inserted { result.append(column) }
		}
		return result + tableProposals(tables) + keywords.map { Proposal(label: $0, insertText: $0, detail: nil, kind: .keyword) }
	}

	/// Quotes a name that is not a plain identifier.
	public static func quote(_ name: String, _ dialect: SQLStatements.Dialect) -> String {
		let plain = name.utf8.first.map { !$0.isASCIIDigit } == true
			&& name.utf8.allSatisfy { $0.isASCIIAlphanumeric || $0 == UInt8(ascii: "_") }
		if plain, !reserved.contains(name.lowercased()) { return name }
		let mark = dialect == .mysql ? "`" : "\""
		return mark + name.replacingOccurrences(of: mark, with: mark + mark) + mark
	}

	// MARK: Names

	/// A table, or a column of the first of the tables that has it.
	struct SchemaName: Equatable, Sendable {
		/// Tables of a statement looked at.
		static let maxTables = 8

		var tables: [TableReference]
		var column: String?

		/// The table of the name and its column, nil when the database knows none.
		func find(in known: [SchemaTable], columns: (SchemaTable) async -> [SchemaColumn]) async -> (table: SchemaTable, column: SchemaColumn?)? {
			for reference in tables.prefix(Self.maxTables) {
				guard let table = SQLCompletion.table(reference, in: known) else { continue }
				guard let column else { return (table, nil) }
				if let found = await columns(table).first(where: { $0.name.caseInsensitiveCompare(column) == .orderedSame }) { return (table, found) }
			}
			return nil
		}
	}

	/// What the name at a place of a statement may stand for.
	static func schemaName(in sql: [UInt8], at offset: Int, dialect: SQLStatements.Dialect) -> SchemaName? {
		guard offset >= 0, offset <= sql.count else { return nil }
		let range = statementRange(sql, caret: offset, dialect: dialect), at = offset - range.lowerBound
		let local = Array(sql[range])
		guard let tokens = tokenize(local, caret: -1, mysql: dialect == .mysql),
		      let index = tokens.indices.first(where: { tokens[$0].range.contains(at) && isName(tokens[$0], local, dialect) })
		      	?? tokens.indices.first(where: { tokens[$0].range.upperBound == at && isName(tokens[$0], local, dialect) }) else { return nil }
		return meaning(of: index, tokens, placedReferences(tokens), local)
	}

	/// The places of one statement that write `name`, with what it stands for there.
	static func schemaNames(_ name: String, in statement: [UInt8], dialect: SQLStatements.Dialect) -> [(range: Range<Int>, meaning: SchemaName)] {
		guard let tokens = tokenize(statement, caret: -1, mysql: dialect == .mysql) else { return [] }
		let placed = placedReferences(tokens)
		return tokens.indices.compactMap { index in
			let token = tokens[index]
			guard token.name.caseInsensitiveCompare(name) == .orderedSame, isName(token, statement, dialect),
			      let meaning = meaning(of: index, tokens, placed, statement) else { return nil }
			return (token.kind == .quoted ? token.range.lowerBound + 1..<token.range.upperBound - 1 : token.range, meaning)
		}
	}

	private static func isName(_ token: Token, _ sql: [UInt8], _ dialect: SQLStatements.Dialect) -> Bool {
		// In MySQL a text may stand in double quotes.
		token.kind == .word || token.kind == .quoted && (dialect != .mysql || sql[token.range.lowerBound] == UInt8(ascii: "`"))
	}

	private static func meaning(of index: Int, _ tokens: [Token], _ placed: [(reference: TableReference, token: Int)], _ local: [UInt8]) -> SchemaName? {
		let name = tokens[index].name, references = placed.map(\.reference)
		if let table = placed.first(where: { $0.token == index }) { return SchemaName(tables: [table.reference]) }
		// `ALTER TABLE users`, `DROP TABLE IF EXISTS users` and `REFERENCES users (id)`.
		let before = tokens[..<index].last { !$0.isWord(["exists", "if", "not", "only"]) }
		if before?.isWord(["references", "table", "truncate"]) == true { return SchemaName(tables: [TableReference(written: name)]) }
		if index + 1 < tokens.count, tokens[index + 1].isSymbol(".") { return SchemaName(tables: [table(called: name, in: references)]) }
		guard index + 1 >= tokens.count || !tokens[index + 1].isSymbol("(") || local[tokens[index].range.lowerBound] == UInt8(ascii: "`") else { return nil }
		if index > 1, tokens[index - 1].isSymbol(".") { return SchemaName(tables: [table(called: tokens[index - 2].name, in: references)], column: name) }
		return references.isEmpty ? nil : SchemaName(tables: references, column: name)
	}

	/// The table with the alias or name, else one the statement does not list.
	private static func table(called name: String, in references: [TableReference]) -> TableReference {
		references.first { $0.alias?.caseInsensitiveCompare(name) == .orderedSame }
			?? references.first { $0.alias == nil && $0.name.caseInsensitiveCompare(name) == .orderedSame }
			?? TableReference(schema: nil, name: name, alias: nil)
	}

	static func table(_ reference: TableReference, in tables: [SchemaTable]) -> SchemaTable? {
		tables.first { $0.name.caseInsensitiveCompare(reference.name) == .orderedSame
			&& (reference.schema == nil || $0.schema?.caseInsensitiveCompare(reference.schema ?? "") == .orderedSame) }
	}

	// MARK: Reading

	struct Token {
		enum Kind { case word, quoted, string, comment, symbol }
		var kind: Kind
		var range: Range<Int>
		var name: String

		func isWord(_ words: Set<String>) -> Bool { kind == .word && words.contains(name.lowercased()) }
		func isSymbol(_ text: String) -> Bool { kind == .symbol && name == text }
	}

	private static let tableKeywords: Set<String> = ["from", "join", "into", "update", "table", "truncate"]
	/// Keywords that end a table list.
	private static let clauseKeywords: Set<String> = [
		"select", "from", "where", "on", "group", "order", "having", "limit", "set", "values", "join", "using", "union",
		"returning", "offset", "into", "update", "table", "and", "or",
	]
	/// Words that follow a table name without being its alias.
	private static let afterTable: Set<String> = [
		"where", "on", "join", "left", "right", "inner", "outer", "cross", "natural", "full", "group", "order", "limit",
		"set", "using", "union", "having", "values", "select", "returning", "offset", "fetch", "for", "window", "except",
		"intersect", "straight_join", "partition", "force", "use", "ignore", "as", "lateral",
	]

	/// The statement the caret is in, or what follows the last one.
	private static func statementRange(_ bytes: [UInt8], caret: Int, dialect: SQLStatements.Dialect) -> Range<Int> {
		let text = String(decoding: bytes, as: UTF8.self)
		let ranges = SQLStatements.ranges(in: text, dialect: dialect)
		if let found = ranges.first(where: { $0.lowerBound <= caret && caret <= $0.upperBound
			&& !(caret == $0.upperBound && bytes[$0.upperBound - 1] == UInt8(ascii: ";")) }) { return found }
		let start = ranges.last(where: { $0.upperBound <= caret })?.upperBound ?? 0
		return start..<max(start, bytes.count)
	}

	/// nil when the caret is inside a string, a comment or a quoted name.
	static func tokenize(_ b: [UInt8], caret: Int, mysql: Bool) -> [Token]? {
		var tokens: [Token] = []
		var i = 0
		func text(_ r: Range<Int>) -> String { String(decoding: b[r], as: UTF8.self) }
		func at(_ k: Int) -> UInt8 { k < b.count ? b[k] : 0 }
		while i < b.count {
			let c = b[i], start = i
			if c.isASCIISpace { i += 1; continue }
			var kind = Token.Kind.symbol
			var closed = true
			if c == UInt8(ascii: "-") && at(i + 1) == c || c == UInt8(ascii: "#") && mysql {
				while i < b.count, b[i] != 0x0A { i += 1 }
				kind = .comment
				closed = i < b.count
			} else if c == UInt8(ascii: "/") && at(i + 1) == UInt8(ascii: "*") {
				i += 2
				while i < b.count, !(b[i] == UInt8(ascii: "*") && at(i + 1) == UInt8(ascii: "/")) { i += 1 }
				closed = i < b.count
				i = min(b.count, i + 2)
				kind = .comment
			} else if c == UInt8(ascii: "'") || c == UInt8(ascii: "\"") || c == UInt8(ascii: "`") {
				i += 1
				closed = false
				while i < b.count {
					if b[i] == c {
						if at(i + 1) == c { i += 2; continue }
						closed = true
						i += 1
						break
					}
					if b[i] == UInt8(ascii: "\\") && c == UInt8(ascii: "'") && mysql { i += 1 }
					i += 1
				}
				i = min(i, b.count)
				kind = c == UInt8(ascii: "'") ? .string : .quoted
			} else if c.isWordByte {
				while i < b.count, b[i].isWordByte { i += 1 }
				kind = .word
			} else {
				i += 1
			}
			let range = start..<i
			if kind == .comment || kind == .string || kind == .quoted {
				// Inside: after the opening mark and not yet past the closing one.
				let line = kind == .comment && b[start] != UInt8(ascii: "/")
				if caret > start && (closed && !line ? caret < i : caret <= i) { return nil }
			}
			var name = text(range)
			if kind == .quoted {
				let mark = b[start]
				name = String(name.dropFirst().dropLast(closed ? 1 : 0))
				name = name.replacingOccurrences(of: String(UnicodeScalar(mark)) + String(UnicodeScalar(mark)), with: String(UnicodeScalar(mark)))
			}
			if kind != .comment { tokens.append(Token(kind: kind, range: range, name: name)) }
		}
		return tokens
	}

	/// Whether the word at the caret names a table.
	private static func wantsTable(_ before: [Token]) -> Bool {
		guard let last = before.last else { return false }
		if last.isWord(tableKeywords) { return true }
		guard last.isSymbol(",") else { return false }
		// A list of tables: `FROM a, b, |`.
		var depth = 0
		for token in before.reversed() {
			if token.isSymbol(")") { depth += 1 }
			if token.isSymbol("(") {
				depth -= 1
				if depth < 0 { return false }
			}
			if depth == 0, token.isWord(clauseKeywords) { return token.isWord(["from"]) }
		}
		return false
	}

	/// Tables after FROM, JOIN, UPDATE and INTO with their aliases.
	static func references(_ tokens: [Token]) -> [TableReference] { placedReferences(tokens).map(\.reference) }

	/// Also with the token that names the table.
	static func placedReferences(_ tokens: [Token]) -> [(reference: TableReference, token: Int)] {
		var result: [(TableReference, Int)] = []
		var i = 0
		while i < tokens.count {
			guard tokens[i].isWord(["from", "join", "update", "into"]), namesTable(after: i, tokens) else { i += 1; continue }
			let list = tokens[i].isWord(["from"]), isInsert = tokens[i].isWord(["into"])
			i += 1
			while i < tokens.count, tokens[i].isWord(["low_priority", "ignore", "only"]) { i += 1 }
			while i < tokens.count, tokens[i].kind == .word || tokens[i].kind == .quoted {
				var parts = [tokens[i].name]
				i += 1
				while i + 1 < tokens.count, tokens[i].isSymbol("."), tokens[i + 1].kind == .word || tokens[i + 1].kind == .quoted {
					parts.append(tokens[i + 1].name)
					i += 2
				}
				let place = i - 1
				// `FROM unnest(…)` calls a function.
				if !isInsert, i < tokens.count, tokens[i].isSymbol("(") { break }
				var reference = TableReference(schema: parts.count > 1 ? parts[parts.count - 2] : nil, name: parts[parts.count - 1], alias: nil)
				if i < tokens.count, tokens[i].isWord(["as"]) { i += 1 }
				if i < tokens.count, tokens[i].kind == .quoted || tokens[i].kind == .word && !tokens[i].isWord(afterTable) {
					reference.alias = tokens[i].name
					i += 1
				}
				result.append((reference, place))
				// A list of tables: `FROM a x, b y`.
				guard list, i < tokens.count, tokens[i].isSymbol(",") else { break }
				i += 1
			}
		}
		return result
	}

	/// `ON DUPLICATE KEY UPDATE a = 1`, `EXTRACT(YEAR FROM a)`, `IS DISTINCT FROM a` and `SELECT a INTO @b` name none.
	private static func namesTable(after index: Int, _ tokens: [Token]) -> Bool {
		let previous = index > 0 ? tokens[index - 1] : nil
		if tokens[index].isWord(["update"]) { return previous?.isWord(["key", "do", "for", "on"]) != true }
		if tokens[index].isWord(["into"]) { return previous?.isWord(["insert", "replace", "ignore", "merge", "low_priority", "delayed"]) == true }
		guard tokens[index].isWord(["from"]) else { return true }
		if previous?.isWord(["distinct"]) == true, index > 1, tokens[index - 2].isWord(["is", "not"]) { return false }
		var depth = 0, i = index - 1
		while i >= 0 {
			if tokens[i].isSymbol(")") { depth += 1 }
			if tokens[i].isSymbol("(") {
				if depth == 0 { return tokens[i + 1].isWord(["select", "delete", "with"]) || tokens[i + 1].isSymbol("(") }
				depth -= 1
			}
			i -= 1
		}
		return true
	}

	/// Words typed in full are code of their own, Return must not turn them into a name.
	public static var silentWords: Set<String> { Set(keywords.map { $0.lowercased() }) }

	static let keywords: [String] = [
		"SELECT", "FROM", "WHERE", "AND", "OR", "NOT", "NULL", "IS", "IN", "LIKE", "BETWEEN", "EXISTS", "DISTINCT", "AS",
		"JOIN", "LEFT JOIN", "RIGHT JOIN", "INNER JOIN", "CROSS JOIN", "ON", "USING", "GROUP BY", "ORDER BY", "HAVING",
		"LIMIT", "OFFSET", "UNION", "UNION ALL", "ASC", "DESC", "CASE", "WHEN", "THEN", "ELSE", "END",
		"INSERT INTO", "VALUES", "UPDATE", "SET", "DELETE FROM", "RETURNING",
		"CREATE TABLE", "ALTER TABLE", "DROP TABLE", "CREATE INDEX", "PRIMARY KEY", "FOREIGN KEY", "REFERENCES",
		"COUNT", "SUM", "AVG", "MIN", "MAX", "COALESCE", "CAST", "BEGIN", "COMMIT", "ROLLBACK", "EXPLAIN", "WITH",
	]

	/// Words that need quotes as names.
	private static let reserved: Set<String> = Set(keywords.filter { !$0.contains(" ") }.map { $0.lowercased() }
		+ ["table", "index", "key", "order", "group", "user", "default", "check", "column", "constraint"])
}

nonisolated extension UInt8 {
	var isASCIIDigit: Bool { self >= 0x30 && self <= 0x39 }
	var isASCIIAlphanumeric: Bool { isASCIIDigit || (self | 0x20) >= 0x61 && (self | 0x20) <= 0x7A }
	var isASCIISpace: Bool { self == 0x20 || self == 0x09 || self == 0x0A || self == 0x0D || self == 0x0C }
	var isWordByte: Bool { isASCIIAlphanumeric || self == UInt8(ascii: "_") || self == UInt8(ascii: "$") || self >= 0x80 }
}
