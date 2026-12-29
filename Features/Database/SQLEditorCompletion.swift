import Foundation

/// The tables and columns of the chosen connection, read once and kept until the schema
/// changes. Only an open connection is asked, completion never connects.
@MainActor
final class SQLSchemaCache {
	private var target: DatabaseTarget?
	private var tables: [SchemaTable]?
	private var columns: [String: [SchemaColumn]] = [:]
	private var database: PHPDatabase?
	private var reading: Task<Void, Never>?
	/// Lives as long as the project, so the observer is never removed.
	init() {
		NotificationCenter.default.addObserver(forName: .databaseSchemaDidChange, object: nil, queue: .main) { [weak self] _ in
			MainActor.assumeIsolated { self?.clear() }
		}
	}

	private func clear() {
		tables = nil
		columns = [:]
		database = nil
		reading?.cancel()
		reading = nil
	}

	/// All tables with their columns and keys, nil until they are read. The editor never waits for them.
	func database(of target: DatabaseTarget, in session: any DatabaseSession) -> PHPDatabase? {
		if self.target != target {
			self.target = target
			clear()
		}
		if reading == nil {
			reading = Task { [weak self] in
				// What cannot be read is not asked for again until the schema changes.
				guard let found = try? await session.structures(), !Task.isCancelled else { return }
				self?.database = PHPDatabase(found, dialect: target.dialect)
			}
		}
		return database
	}

	func tables(of target: DatabaseTarget, in session: any DatabaseSession) async -> [SchemaTable] {
		if self.target != target {
			self.target = target
			clear()
		}
		if let tables { return tables }
		let found = (try? await session.tables()) ?? []
		tables = found
		return found
	}

	func columns(of table: SchemaTable, in session: any DatabaseSession) async -> [SchemaColumn] {
		if let known = columns[table.displayName] { return known }
		let found = (try? await session.columns(of: table)) ?? []
		columns[table.displayName] = found
		return found
	}
}

/// What the editor knows about tables: from the open connection or from the migrations, never from both.
struct ProjectSchema {
	var tables: [SchemaTable]
	var columns: @MainActor @Sendable (SchemaTable) async -> [SchemaColumn]
	var dialect: SQLStatements.Dialect
	/// Set when the tables are from there.
	var migrations: MigrationSchema?
}

extension DatabaseTarget {
	var dialect: SQLStatements.Dialect {
		switch connection.kind {
		case .mysql: .mysql
		case .postgresql: .postgresql
		case .sqlite: .sqlite
		case .redis: .redis
		}
	}
}

extension Project {
	/// The connection statements run against, also before the SQL section was shown.
	var chosenDatabase: DatabaseTarget? {
		if let madeQuery { return madeQuery.chosen }
		if let remembered = databases.remembered { return remembered }
		let targets = databases.targets
		return targets.count == 1 ? targets.first : nil
	}

	/// The chosen connection of tables while it is open.
	var openDatabase: (target: DatabaseTarget, session: any DatabaseSession)? {
		guard databases.hasOpenSession, let target = chosenDatabase, target.connection.kind != .redis, let session = databases.openSession(for: target) else { return nil }
		return (target, session)
	}

	/// The tables of the chosen connection while it is open, else those of the migrations, nil without both.
	func openSchema() async -> ProjectSchema? {
		guard let (target, session) = openDatabase else {
			guard let found = await migrations.read() else { return nil }
			return ProjectSchema(tables: found.tables, columns: { found.columns(of: $0) }, dialect: found.dialect, migrations: found)
		}
		let schema = sqlSchema
		return ProjectSchema(tables: await schema.tables(of: target, in: session), columns: { [schema] table in await schema.columns(of: table, in: session) },
		                     dialect: target.dialect)
	}

	/// The same tables when the code uses `Nette\Database`.
	var phpDatabase: PHPDatabase? {
		guard php?.index.declarations(of: "Nette\\Database\\Row", in: .type).isEmpty == false else { return nil }
		return openDatabase.map { sqlSchema.database(of: $0.target, in: $0.session) } ?? migrations.database
	}

	/// Names of the chosen connection and keywords in an SQL file.
	func sqlCompletion(for doc: FileDocument) -> LocalCompletion? {
		guard doc.text.language?.name == SyntaxLanguage.sql.name else { return nil }
		return { [weak self] offset, rope in
			// A dump of megabytes is not parsed on every key.
			guard let self, rope.byteCount <= 1 << 19 else { return CompletionList(.null) }
			if let target = chosenDatabase, target.connection.kind == .redis { return await redisProposals(for: rope.string, caret: offset, target) }
			return await proposals(for: rope.string, caret: offset, escaping: nil)
		}
	}

	/// Names and keywords in a statement of a Go file.
	func goSQLCompletion(for doc: FileDocument) -> LocalCompletion? {
		guard doc.text.language?.name == SyntaxLanguage.go.name else { return nil }
		return { [weak self] offset, rope in
			let found = await Task.detached(priority: .userInitiated) { EmbeddedSQL.at(offset, inGo: rope.bytes(in: 0..<rope.byteCount)) }.value
			guard let self, let found else { return CompletionList(.null) }
			return await proposals(for: found.text, caret: offset - found.range.lowerBound, escaping: found.quote)
		}
	}

	private func redisProposals(for text: String, caret: Int, _ target: DatabaseTarget) async -> CompletionList {
		var keys: [SchemaTable] = []
		if let session = databases.openSession(for: target) { keys = await sqlSchema.tables(of: target, in: session) }
		guard let found = RedisCommand.proposals(in: text, caret: caret, keys: keys) else { return CompletionList(.null) }
		// A key may hold characters that end a word, so its place is given.
		let rope = Rope(text), range = LSPRange(start: rope.position(ofByte: found.start, encoding: .utf16), end: rope.position(ofByte: caret, encoding: .utf16))
		return CompletionList(["isIncomplete": .bool(false), "items": .array(found.words.enumerated().map { number, word in
			var json: [String: JSONValue] = [
				"label": .string(word.label), "filterText": .string(word.insert), "sortText": .string(String(100_000 + number)),
				"kind": .number(word.isKey ? 5 : 14), "textEdit": ["range": range.json, "newText": .string(word.insert)],
			]
			if let detail = word.detail { json["detail"] = .string(detail) }
			return .object(json)
		})])
	}

	/// `quote` is that of the PHP string the statement is in.
	private func proposals(for sql: String, caret: Int, escaping quote: UInt8?) async -> CompletionList {
		let schema = await openSchema(), dialect = schema?.dialect ?? chosenDatabase?.dialect ?? .sqlite
		guard let analysis = SQLCompletion.analyze(sql, caret: caret, dialect: dialect) else { return CompletionList(.null) }
		let columns: @MainActor @Sendable (SchemaTable) async -> [SchemaColumn] = { await schema?.columns($0) ?? [] }
		let found = await SQLCompletion.proposals(for: analysis, tables: schema?.tables ?? [], dialect: dialect, columns: columns)
		return list(found, escaping: quote)
	}

	private func list(_ found: [SQLCompletion.Proposal], escaping quote: UInt8?) -> CompletionList {
		let mark = quote.map { String(UnicodeScalar($0)) }
		let items = found.enumerated().map { number, proposal -> JSONValue in
			let text = mark.map { proposal.insertText.replacingOccurrences(of: $0, with: "\\" + $0) } ?? proposal.insertText
			var json: [String: JSONValue] = [
				"label": .string(proposal.label), "filterText": .string(proposal.label),
				"insertText": .string(text), "sortText": .string(String(100_000 + number)),
				"kind": .number(proposal.kind == .column ? 5 : proposal.kind == .table ? 7 : 14),
			]
			if let detail = proposal.detail { json["detail"] = .string(detail) }
			return .object(json)
		}
		var list = CompletionList(["isIncomplete": .bool(false), "items": .array(items)])
		list.silentWords = SQLCompletion.silentWords
		return list
	}

	// MARK: PHP

	/// Tables, columns and keys for the string at the caret of a PHP file, nil when it holds something else.
	func stringCompletion(_ context: PHPStringContext) async -> CompletionList {
		if let (statement, caret) = context.sql { return await proposals(for: statement.text, caret: caret, escaping: statement.quote) }
		if context.wantsService { return Self.list(await netteServices()?.services.filter(\.isNamed) ?? []) }
		// Names of `Nette\Database` are written without quotes.
		var found = context.keys.map { SQLCompletion.Proposal(label: $0, insertText: $0, detail: nil, kind: .column) }
		found += context.related.map { .init(label: $0.name, insertText: $0.name, detail: $0.detail, kind: .table) }
		if context.wantsTable, let schema = await openSchema() {
			let related = Set(found.map(\.label))
			found += schema.tables.filter { !related.contains($0.name) }.map { .init(label: $0.name, insertText: $0.name, detail: $0.isView ? "view" : nil, kind: .table) }
		}
		found += await columns(of: context.tables)
		return list(found, escaping: nil)
	}

	/// The columns of tables, by their names.
	func columns(of names: [String]) async -> [SQLCompletion.Proposal] {
		guard !names.isEmpty, let schema = await openSchema() else { return [] }
		var result: [SQLCompletion.Proposal] = []
		for name in names {
			guard let table = schema.tables.first(where: { $0.displayName.lowercased() == name.lowercased() || $0.name.lowercased() == name.lowercased() }) else { continue }
			for column in await schema.columns(table) where !result.contains(where: { $0.label == column.name }) {
				result.append(.init(label: column.name, insertText: column.name, detail: column.type.isEmpty ? table.name : table.name + " · " + column.type, kind: .column))
			}
		}
		return result
	}

	/// The names in the statements of a PHP file that the open connection or the migrations do not know.
	func unknownNames(in statements: [EmbeddedSQL]) async -> [SQLCheck.Problem] {
		await unknownNames(in: statements.map { ($0.range.lowerBound, $0.sql) })
	}

	/// Has the names in an SQL or Go file of the project or in a new query checked against the open connection or the migrations.
	func inspectSQL(_ doc: FileDocument) {
		guard doc.url.map(contains) ?? true else { return }
		let isGo = doc.text.language?.name == SyntaxLanguage.go.name
		doc.text.sqlFileInspection = { [weak self, weak doc] rope in
			if isGo {
				// Nothing to compare with, so the file is not read.
				guard await self?.openSchema() != nil else { return [] }
				let found = await Task.detached(priority: .utility) { EmbeddedSQL.all(inGo: rope.bytes(in: 0..<rope.byteCount)) }.value
				return await self?.unknownNames(in: found) ?? []
			}
			guard rope.byteCount <= SQLCheck.maxFile, let self, let schema = await openSchema() else { return [] }
			// A migration works with the tables of its time.
			if schema.migrations != nil, let url = doc?.url, migrations.isMigration(url) { return [] }
			let dialect = schema.dialect
			let statements = await Task.detached(priority: .utility) { SQLCheck.statements(inFile: rope.string, dialect: dialect) }.value
			return await unknownNames(in: statements)
		}
		doc.text.scheduleSyntaxCheck()
	}

	private func unknownNames(in statements: [(start: Int, sql: [UInt8])]) async -> [SQLCheck.Problem] {
		guard !statements.isEmpty, let schema = await openSchema() else { return [] }
		guard let migrations = schema.migrations else {
			return await SQLCheck.problems(inAll: statements, tables: schema.tables, dialect: schema.dialect, columns: schema.columns)
		}
		return await migrations.problems(inAll: statements)
	}

	/// Checks the statements of open files again after the connection or its schema changed.
	func checkSQL() {
		for doc in FileDocument.all where doc.url.map(contains) ?? true && (doc.text.sqlInspection != nil || doc.text.sqlFileInspection != nil) {
			doc.text.scheduleSyntaxCheck()
		}
	}

	func watch(_ databases: DatabaseWorkspace) {
		let check: @MainActor () -> Void = { [weak self] in self?.checkSQL() }
		databases.onOpen.append(check)
		// Read ahead, so the first question about a row has an answer.
		databases.onOpen.append { [weak self] in _ = self?.phpDatabase }
		NotificationCenter.default.addObserver(forName: .databaseSchemaDidChange, object: databases, queue: .main) { _ in
			MainActor.assumeIsolated { check() }
		}
	}
}
