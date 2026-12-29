import Foundation

/// Names of tables and columns in a statement that the connected database does not know. A name is
/// reported only when nothing in the statement leaves it to a guess.
nonisolated struct SQLCheck {
	struct Problem: Equatable, Sendable {
		enum Kind: Equatable, Sendable {
			case unknownTable
			/// Nil when none of the tables of the statement has it.
			case unknownColumn(table: String?)
		}
		var kind: Kind
		var name: String
		/// Bytes in the statement.
		var range: Range<Int>
		/// The names are compared with the migrations of the project, not with a database.
		var isByMigrations = false
	}

	/// Who reports the problems of an SQL file. Also the language's name.
	static let source = "SQL"
	/// Bytes of a file that is checked. Larger ones are data.
	static let maxFile = 1 << 17

	private static let checked: Set<String> = ["select", "insert", "update", "delete", "replace", "with", "explain"]
	/// Names every table has or that stand for other rows.
	private static let builtIn: Set<String> = ["ctid", "dual", "oid", "rowid", "_rowid_", "tableoid", "xmax", "xmin"]
	/// Tables of the server itself, which are not listed.
	private static func isSystem(_ table: String) -> Bool { table.hasPrefix("pg_") || table.hasPrefix("sqlite_") }
	private static let comparing: Set<String> = ["between", "in", "is", "like", "ilike", "regexp", "rlike"]

	private let sql: [UInt8]
	private let tokens: [SQLCompletion.Token]
	private let dialect: SQLStatements.Dialect

	/// The problems of statements that belong together, with places counted from where each starts. Off the main thread.
	@concurrent static func problems(inAll statements: [(start: Int, sql: [UInt8])], tables: [SchemaTable], dialect: SQLStatements.Dialect,
	                                 columns: @Sendable (SchemaTable) async -> [SchemaColumn]) async -> [Problem] {
		let made = Set(statements.flatMap { created(in: $0.sql) })
		var result: [Problem] = []
		for statement in statements {
			if Task.isCancelled { return [] }
			for var problem in await problems(in: statement.sql, tables: tables, created: made, dialect: dialect, columns: columns) {
				problem.range = problem.range.lowerBound + statement.start..<problem.range.upperBound + statement.start
				result.append(problem)
			}
		}
		return result
	}

	/// `created` are tables that other code makes, in lowercase.
	static func problems(in sql: [UInt8], tables: [SchemaTable], created: Set<String> = [], dialect: SQLStatements.Dialect,
	                     columns: (SchemaTable) async -> [SchemaColumn]) async -> [Problem] {
		guard let tokens = SQLCompletion.tokenize(sql, caret: -1, mysql: dialect == .mysql), !tables.isEmpty else { return [] }
		return await SQLCheck(sql: sql, tokens: tokens, dialect: dialect).run(tables, created, columns)
	}

	/// The statements of an SQL file with their places. None when one of them changes tables, as in a dump or a migration:
	/// the database may be as it was before the file or long after it.
	static func statements(inFile sql: String, dialect: SQLStatements.Dialect) -> [(start: Int, sql: [UInt8])] {
		guard dialect != .redis, sql.utf8.count <= maxFile else { return [] }
		let bytes = Array(sql.utf8)
		let found = SQLStatements.ranges(in: sql, dialect: dialect).map { (start: $0.lowerBound, sql: Array(bytes[$0])) }
		let changesTables = found.contains { ["alter", "create", "drop", "rename"].contains(SQLStatements.keyword(of: String(decoding: $0.sql, as: UTF8.self))) }
		return changesTables ? [] : found
	}

	/// The tables that the statement creates, in lowercase.
	static func created(in sql: [UInt8]) -> [String] {
		guard let tokens = SQLCompletion.tokenize(sql, caret: -1, mysql: true), let start = tokens.firstIndex(where: { $0.isWord(["create"]) }),
		      let table = tokens[start...].prefix(4).firstIndex(where: { $0.isWord(["table", "view"]) }) else { return [] }
		let name = tokens[(table + 1)...].drop { $0.isWord(["if", "not", "exists"]) }.first
		return name.map { [$0.name.lowercased()] } ?? []
	}

	private func run(_ tables: [SchemaTable], _ created: Set<String>, _ columns: (SchemaTable) async -> [SchemaColumn]) async -> [Problem] {
		guard let first = tokens.first(where: { !$0.isSymbol("(") }), first.isWord(Self.checked) else { return [] }
		var found: [Problem] = []
		let derived = derivedNames()
		/// The columns by the names the statement calls the tables. Nil for one that may have others.
		var known: [String: [Set<String>?]] = [:]
		var isClosed = derived.isEmpty && !tokens.contains { $0.isWord(["lateral", "json_table", "unnest"]) }
		let references = SQLCompletion.placedReferences(tokens)
		for (reference, place) in references {
			let name = reference.name.lowercased(), token = tokens[place]
			var names: Set<String>?
			if touchesHole(token) || reference.schema != nil || derived.contains(name) || created.contains(name) || Self.builtIn.contains(name) || Self.isSystem(name) || isNumber(token) {
				isClosed = false
			} else if let table = tables.first(where: { $0.name.lowercased() == name }) {
				let list = await columns(table)
				names = list.isEmpty ? nil : Set(list.map { $0.name.lowercased() })
				if names == nil { isClosed = false }
			} else {
				isClosed = false
				found.append(Problem(kind: .unknownTable, name: reference.name, range: token.range))
			}
			known[(reference.alias ?? reference.name).lowercased(), default: []].append(names)
		}
		// A table that comes from the code, as in `FROM $table` and `FROM ?name`.
		if tokens.indices.contains(where: { tokens[$0].isWord(["from", "join", "update", "into"]) && $0 + 1 < tokens.count && (isHole(tokens[$0 + 1]) || tokens[$0 + 1].isSymbol("?")) }) { isClosed = false }
		let all = known.values.flatMap { $0 }.reduce(into: Set<String>()) { $0.formUnion($1 ?? []) }
		let aliases = isClosed ? selectAliases() : []
		for at in tokens.indices where isName(at) {
			let token = tokens[at], name = token.name.lowercased()
			if at > 1, tokens[at - 1].isSymbol("."), [.word, .quoted].contains(tokens[at - 2].kind) {
				guard at < 3 || !tokens[at - 3].isSymbol("."), let owners = known[tokens[at - 2].name.lowercased()], !Self.builtIn.contains(name),
				      owners.allSatisfy({ $0 != nil }), !owners.contains(where: { $0?.contains(name) == true }) else { continue }
				found.append(Problem(kind: .unknownColumn(table: table(called: tokens[at - 2].name, references.map(\.reference))), name: token.name, range: token.range))
			} else if isClosed, !all.isEmpty, !references.contains(where: { $0.token == at }), isColumn(at), !all.contains(name),
			          !aliases.contains(name), !Self.builtIn.contains(name) {
				let single = Set(references.map { $0.reference.name }).count == 1 ? references.first?.reference.name : nil
				found.append(Problem(kind: .unknownColumn(table: single), name: token.name, range: token.range))
			}
		}
		return found.sorted { $0.range.lowerBound < $1.range.lowerBound }
	}

	private func table(called name: String, _ references: [SQLCompletion.TableReference]) -> String? {
		references.first { ($0.alias ?? $0.name).lowercased() == name.lowercased() }?.name
	}

	// MARK: Tokens

	private func isHole(_ token: SQLCompletion.Token) -> Bool { sql[token.range.lowerBound] == EmbeddedSQL.hole }

	/// Whether a part of the name comes from the code.
	private func touchesHole(_ token: SQLCompletion.Token) -> Bool {
		token.range.lowerBound > 0 && sql[token.range.lowerBound - 1] == EmbeddedSQL.hole
			|| token.range.upperBound < sql.count && sql[token.range.upperBound] == EmbeddedSQL.hole
			|| token.name.utf8.contains(EmbeddedSQL.hole)
	}

	private func isNumber(_ token: SQLCompletion.Token) -> Bool { token.kind == .word && token.name.utf8.first?.isASCIIDigit == true }

	private func isKeyword(_ token: SQLCompletion.Token) -> Bool {
		guard token.kind == .word else { return false }
		let word = Array(token.name.utf8)[...]
		return SQLLexer.keywords.contains(word) || SQLLexer.constants.contains(word) || Self.comparing.contains(token.name.lowercased())
	}

	/// A name of something, not a keyword, a number, a variable or a function.
	private func isName(_ at: Int) -> Bool {
		let token = tokens[at]
		switch token.kind {
		case .word:
			let isQualified = at > 0 && tokens[at - 1].isSymbol(".")
			guard !isNumber(token), !token.name.hasPrefix("$"), isQualified || !isKeyword(token) else { return false }
		// In MySQL a text may stand in double quotes.
		case .quoted: guard dialect != .mysql || sql[token.range.lowerBound] == UInt8(ascii: "`") else { return false }
		default: return false
		}
		if touchesHole(token) { return false }
		if at > 0, tokens[at - 1].isSymbol("@") || tokens[at - 1].isSymbol(":") || tokens[at - 1].isSymbol("?") { return false }
		return at + 1 >= tokens.count || !tokens[at + 1].isSymbol("(") && !tokens[at + 1].isSymbol(".")
	}

	/// Whether a column stands there: before a comparison, in `ORDER BY` or in the list after `INSERT INTO`.
	private func isColumn(_ at: Int) -> Bool {
		if at + 1 < tokens.count {
			let next = tokens[at + 1]
			if ["=", "<", ">", "!"].contains(where: next.isSymbol) || next.isWord(Self.comparing) { return true }
			if next.isWord(["not"]), at + 2 < tokens.count, tokens[at + 2].isWord(Self.comparing) { return true }
		}
		if at > 1, tokens[at - 1].isWord(["by"]), tokens[at - 2].isWord(["order", "group"]) { return true }
		// `INSERT INTO t (a, b)`.
		var i = at - 1
		while i >= 0, tokens[i].isSymbol(",") || [.word, .quoted].contains(tokens[i].kind) && !tokens[i].isWord(["select", "values"]) { i -= 1 }
		return i > 1 && tokens[i].isSymbol("(") && tokens[i - 2].isWord(["into"])
	}

	/// The names of `WITH a AS (…)` and `(SELECT …) a`.
	private func derivedNames() -> Set<String> {
		var result: Set<String> = []
		var opened: [Int] = []
		for at in tokens.indices {
			if tokens[at].isSymbol("(") { opened.append(at) }
			guard tokens[at].isSymbol(")"), let start = opened.popLast(), start + 1 < at, tokens[start + 1].isWord(["select", "with", "values"]) || tokens[start + 1].isSymbol("(") else { continue }
			// After it, in the list of tables.
			var next = at + 1
			if next < tokens.count, tokens[next].isWord(["as"]) { next += 1 }
			if start > 0, tokens[start - 1].isWord(["from", "join", "lateral"]) || tokens[start - 1].isSymbol(","), next < tokens.count, isName(next) {
				result.insert(tokens[next].name.lowercased())
			}
			// Before it, also with `a (x, y) AS` and `AS MATERIALIZED`.
			var before = start - 1
			while before > 0, tokens[before].isWord(["materialized", "not"]) { before -= 1 }
			guard before > 0, tokens[before].isWord(["as"]) else { continue }
			before -= 1
			if tokens[before].isSymbol(")") { while before > 0, !tokens[before].isSymbol("(") { before -= 1 }; before -= 1 }
			if before >= 0, [.word, .quoted].contains(tokens[before].kind) { result.insert(tokens[before].name.lowercased()) }
		}
		return result
	}

	/// The names given to results: `count(*) AS total` and `count(*) total`.
	private func selectAliases() -> Set<String> {
		var result: Set<String> = []
		for at in tokens.indices.dropFirst() where [.word, .quoted, .string].contains(tokens[at].kind) {
			let previous = tokens[at - 1]
			let isAlias = previous.isWord(["as"]) || !isKeyword(tokens[at])
				&& (previous.isSymbol(")") || [.word, .quoted, .string].contains(previous.kind) && !isKeyword(previous) || previous.isWord(["end"]))
			if isAlias { result.insert(tokens[at].name.trimmingCharacters(in: CharacterSet(charactersIn: "'")).lowercased()) }
		}
		return result
	}
}
