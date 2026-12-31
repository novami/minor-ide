import Foundation

/// The tables as the SQL migrations of a project leave them. The files are only read, no statement runs.
/// What cannot be told for certain is marked, so nothing wrong is reported about it.
nonisolated struct MigrationSchema: Sendable, Equatable {
	/// The bytes of a file that name a table or a column.
	struct Place: Sendable, Equatable {
		var path: String
		var range: Range<Int>
	}

	/// Bytes of files read altogether.
	static let maxBytes = 32 << 20

	/// Relative to the project, empty for the project itself.
	var folder: String
	var dialect: SQLStatements.Dialect
	private(set) var structures: [TableStructure] = []
	private(set) var views: [SchemaTable] = []
	/// Every table the files leave behind is known. False when they change one that they do not create.
	private(set) var isComplete = true
	/// Tables, in lowercase, that may have other columns than those listed.
	private var uncertain: Set<String> = []
	/// Tables, in lowercase, that may have other foreign keys than those listed.
	private var uncertainKeys: Set<String> = []
	/// The same of indexes.
	private var uncertainIndexes: Set<String> = []
	private var places: [String: Place] = [:]
	private var columnPlaces: [String: Place] = [:]
	private var indexPlaces: [String: Place] = [:]

	var tables: [SchemaTable] { structures.map(\.table) + views }

	func columns(of table: SchemaTable) -> [SchemaColumn] {
		structures.first { $0.table == table }?.columns ?? []
	}

	/// The columns when there are no others, else none.
	func certainColumns(of table: SchemaTable) -> [SchemaColumn] {
		isCertain(table) ? columns(of: table) : []
	}

	func isCertain(_ table: SchemaTable) -> Bool { !uncertain.contains(table.displayName.lowercased()) }

	func hasCertainKeys(_ table: SchemaTable) -> Bool { !uncertainKeys.contains(table.displayName.lowercased()) }

	func hasCertainIndexes(_ table: SchemaTable) -> Bool { !uncertainIndexes.contains(table.displayName.lowercased()) }

	/// Tables in which tools note the migrations that ran.
	static let records: Set<String> = [
		"_migrations", "doctrine_migration_versions", "flyway_schema_history", "goose_db_version", "gorp_migrations", "migrations", "phinxlog", "schema_migrations",
	]

	/// Names in statements that the migrations rule out.
	func problems(inAll statements: [(start: Int, sql: [UInt8])]) async -> [SQLCheck.Problem] {
		await SQLCheck.problems(inAll: statements, tables: tables, dialect: dialect) { certainColumns(of: $0) }.compactMap { problem in
			if problem.kind == .unknownTable, !isComplete || Self.records.contains(problem.name.lowercased()) { return nil }
			var problem = problem
			problem.isByMigrations = true
			return problem
		}
	}

	/// Where a table is created or a column got its last definition.
	func place(of table: SchemaTable, column: String?) -> Place? {
		let key = table.displayName.lowercased()
		return column.flatMap { columnPlaces[key + "\n" + $0.lowercased()] } ?? places[key]
	}

	func place(of index: TableStructure.Index, in table: SchemaTable) -> Place? {
		indexPlaces[table.displayName.lowercased() + "\n" + index.name.lowercased()] ?? place(of: table, column: index.columns.first)
	}
}

// MARK: Files

nonisolated extension MigrationSchema {
	/// The folder of the migrations among the files of a project: the one with the most numbered SQL files.
	/// `creates` tells whether a file creates a table.
	static func folder(in files: [String], creates: (String) -> Bool) -> String? {
		var numbered: [String: [String]] = [:]
		for file in files where file.lowercased().hasSuffix(".sql") {
			let parts = file.split(separator: "/")
			guard isNumbered(String(parts.last ?? "")), !parts.dropLast().contains(where: { apart.contains($0.lowercased()) }) else { continue }
			numbered[parts.dropLast().joined(separator: "/"), default: []].append(file)
		}
		let folders = numbered.sorted { $0.value.count != $1.value.count ? $0.value.count > $1.value.count : $0.key < $1.key }
		return folders.first { $0.value.contains(where: creates) }?.key
	}

	/// Folders with SQL that is not of the project itself.
	private static let apart: Set<String> = ["test", "tests", "testdata", "fixtures", "examples", "vendor", "node_modules"]

	/// `001_users.sql`, `2024-05-01-users.sql`, `V2__users.sql`
	private static func isNumbered(_ name: String) -> Bool {
		let start = name.first == "V" || name.first == "v" ? name.dropFirst() : name[...]
		return start.first.map { $0.isASCII && $0.isNumber } ?? false
	}

	/// The files right in the folder in the order they run, `2.sql` before `10.sql`. Those that take changes back are left out.
	static func files(of folder: String, in files: [String]) -> [String] {
		let start = folder.isEmpty ? "" : folder + "/"
		return files.filter { file in
			let lowered = file.lowercased()
			return lowered.hasSuffix(".sql") && !lowered.hasSuffix(".down.sql") && file.hasPrefix(start) && !file.dropFirst(start.count).contains("/")
		}.sorted { $0.compare($1, options: [.numeric, .caseInsensitive], locale: nil) == .orderedAscending }
	}

	/// The length of a file without its part that takes the changes back, as `-- +goose Down` or `-- migrate:down` starts it.
	static func upLength(_ text: String) -> Int {
		var length = 0
		for line in text.utf8.split(separator: 10, omittingEmptySubsequences: false) {
			let start = line.drop { $0 == 32 || $0 == 9 }
			if start.starts(with: "--".utf8) {
				let words = String(decoding: start.dropFirst(2), as: UTF8.self).lowercased().split(whereSeparator: { $0 == " " || $0 == "\r" || $0 == "\t" })
				if words.starts(with: ["+goose", "down"]) || words.starts(with: ["+migrate", "down"]) || words.first == "migrate:down" { return length }
			}
			length += line.count + 1
		}
		return text.utf8.count
	}

	/// The server the files are written for, nil when nothing in them tells.
	static func dialect(of texts: [String]) -> SQLStatements.Dialect? {
		func has(_ marks: [String]) -> Bool { texts.contains { text in marks.contains { text.range(of: $0, options: .caseInsensitive) != nil } } }
		if has(["AUTO_INCREMENT", "ENGINE=", "ENGINE =", "TABLE `", "EXISTS `"]) { return .mysql }
		if has(["AUTOINCREMENT", "PRAGMA "]) { return .sqlite }
		if has(["SERIAL", "TIMESTAMPTZ", "JSONB", "AS IDENTITY", "$$", "CREATE EXTENSION", "public."]) { return .postgresql }
		return nil
	}

	/// Reads the files in their order. `fallback` is the server when the files do not tell.
	/// Without `isWhole` some file could not be read, so nothing is certain.
	init(folder: String, files: [(path: String, text: String)], isWhole: Bool = true, fallback: SQLStatements.Dialect = .mysql) {
		let dialect = Self.dialect(of: files.map(\.text)) ?? fallback
		var reader = MigrationReader(dialect: dialect)
		for file in files {
			var bytes = Array(file.text.utf8.prefix(Self.upLength(file.text)))
			// A byte order mark is no part of the first word.
			if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.replaceSubrange(0..<3, with: [32, 32, 32]) }
			for range in SQLStatements.ranges(in: String(decoding: bytes, as: UTF8.self), dialect: dialect) {
				reader.read(Array(bytes[range]), at: range.lowerBound, of: file.path)
			}
		}
		self.folder = folder
		self.dialect = dialect
		isComplete = reader.isComplete && !reader.isUnclear && isWhole
		for (key, table) in reader.tables.sorted(by: { $0.key < $1.key }) {
			structures.append(TableStructure(table: table.table, columns: table.columns.map(\.column),
			                                 keys: table.keys.map(\.key).filter { reader.tables[$0.target.lowercased()] != nil }, indexes: table.indexes.map(\.index),
			                                 defaults: Dictionary(table.columns.compactMap { one in one.value.map { (one.column.name.lowercased(), $0) } }, uniquingKeysWith: { $1 })))
			if table.isUncertain || reader.isUnclear || !isWhole { uncertain.insert(key) }
			let isWholeKeys = table.keys.allSatisfy { reader.tables[$0.key.target.lowercased()] != nil }
			if table.hasUncertainKeys || !isWholeKeys { uncertainKeys.insert(key) }
			if table.hasUncertainIndexes || reader.hasUnclearIndexes { uncertainIndexes.insert(key) }
			for index in table.indexes { indexPlaces[key + "\n" + index.index.name.lowercased()] = index.place }
			places[key] = table.place
			for column in table.columns { columnPlaces[key + "\n" + column.column.name.lowercased()] = column.place }
		}
		for (key, view) in reader.views.sorted(by: { $0.key < $1.key }) {
			views.append(view.table)
			places[key] = view.place
		}
	}
}
