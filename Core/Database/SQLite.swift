import Foundation
import os
import SQLite3

/// A SQLite database file through the system library. A read-only session cannot be talked
/// into writing: the file is opened read only and attaching other files is denied.
nonisolated public final class SQLiteSession: DatabaseSession, @unchecked Sendable {
	public let isWritable: Bool
	private let queue = DispatchQueue(label: "cz.novami.minor.ide.sqlite", qos: .userInitiated)
	/// Used on `queue` only.
	private var db: OpaquePointer?
	/// `cancel` raises it. Work started before then stops.
	private let generation = OSAllocatedUnfairLock(initialState: 0)
	/// The generation the running work started in (`queue` only).
	private var active = 0

	private init(db: OpaquePointer, writable: Bool) {
		self.db = db
		isWritable = writable
	}

	deinit { sqlite3_close_v2(db) }

	/// A file has no connection to lose.
	public var isOpen: Bool { true }

	/// Whether a database, or the journal of one, is at `url`.
	public static func exists(at url: URL) -> Bool {
		["", "-journal", "-wal"].contains { FileManager.default.fileExists(atPath: url.path + $0) }
	}

	/// Creates an empty database. Nothing existing is overwritten, and a left-over journal
	/// would be applied to the new file, so it counts as existing.
	public static func create(at url: URL) throws {
		guard !exists(at: url) else { throw CocoaError(.fileWriteFileExists) }
		// An empty file is an empty database.
		try Data().write(to: url, options: .withoutOverwriting)
	}

	/// Opens an existing database file, a missing one is not created.
	public static func open(path: String, writable: Bool) async throws -> SQLiteSession {
		try await Task.detached(priority: .userInitiated) {
			var db: OpaquePointer?
			let flags = writable ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY
			guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
				let error = DatabaseError(message(db))
				sqlite3_close_v2(db)
				throw error
			}
			let session = SQLiteSession(db: db, writable: writable)
			try session.configure(db)
			return session
		}.value
	}

	private func configure(_ db: OpaquePointer) throws {
		sqlite3_busy_timeout(db, 3000)
		// Reading the schema tells a database from any other file.
		guard sqlite3_exec(db, "PRAGMA trusted_schema = OFF; PRAGMA schema_version", nil, nil, nil) == SQLITE_OK else {
			throw DatabaseError(Self.message(db))
		}
		if !isWritable {
			sqlite3_set_authorizer(db, { _, action, _, _, _, _ in action == SQLITE_ATTACH ? SQLITE_DENY : SQLITE_OK }, nil)
		}
		sqlite3_progress_handler(db, 1000, { context in
			guard let context else { return 0 }
			let session = Unmanaged<SQLiteSession>.fromOpaque(context).takeUnretainedValue()
			return session.isCancelled ? 1 : 0
		}, Unmanaged.passUnretained(self).toOpaque())
	}

	private var isCancelled: Bool { generation.withLock { $0 } != active }

	public func cancel() { generation.withLock { $0 += 1 } }

	public func close() {
		cancel()
		queue.async {
			sqlite3_close_v2(self.db)
			self.db = nil
		}
	}

	/// `since`: the generation `cancel` has to leave alone for the work to start, nil for work
	/// a `cancel` stops only while it runs.
	private func perform<T: Sendable>(since: Int? = nil, _ work: @escaping @Sendable (OpaquePointer) throws -> T) async throws -> T {
		try await withCheckedThrowingContinuation { continuation in
			queue.async {
				self.active = since ?? self.generation.withLock { $0 }
				continuation.resume(with: Result {
					guard !self.isCancelled else { throw CancellationError() }
					guard let db = self.db else { throw CancellationError() }
					return try work(db)
				})
			}
		}
	}

	// MARK: Schema

	public func tables() async throws -> [SchemaTable] {
		let sql = """
		SELECT name, type FROM sqlite_schema WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite^_%' ESCAPE '^'
		ORDER BY type, name COLLATE NOCASE
		"""
		return try await perform { db in
			try self.query(db, sql) { SchemaTable(name: Self.string($0, 0), isView: Self.string($0, 1) == "view") }
		}
	}

	public func columns(of table: SchemaTable) async throws -> [SchemaColumn] {
		try await perform { db in try self.query(db, Self.columnsSQL, bind: table.name, row: Self.column) }
	}

	/// Hidden columns of virtual tables (1) are left out, generated ones (2, 3) stay.
	private static let columnsSQL = "SELECT name, type, \"notnull\", pk FROM pragma_table_xinfo(?1) WHERE hidden <> 1"

	private static func column(_ row: OpaquePointer) -> SchemaColumn {
		SchemaColumn(name: string(row, 0), type: string(row, 1), notNull: sqlite3_column_int(row, 2) != 0, primaryKey: sqlite3_column_int(row, 3) != 0)
	}

	public func indexes(of table: SchemaTable) async throws -> [SchemaObject] {
		let sql = """
		SELECT il.name, il."unique", il.origin, (SELECT group_concat(ii.name, ', ') FROM pragma_index_info(il.name) ii)
		FROM pragma_index_list(?1) il ORDER BY il.seq
		"""
		return try await perform { db in
			try self.query(db, sql, bind: table.name) {
				var parts = [Self.string($0, 3)]
				if sqlite3_column_int($0, 1) != 0 { parts.insert("UNIQUE", at: 0) }
				if Self.string($0, 2) == "pk" { parts.insert("PRIMARY KEY", at: 0) }
				return SchemaObject(name: Self.string($0, 0), detail: parts.filter { !$0.isEmpty }.joined(separator: "  "))
			}
		}
	}

	public func foreignKeys(of table: SchemaTable) async throws -> [SchemaObject] {
		let sql = "SELECT id, \"table\", \"from\", \"to\" FROM pragma_foreign_key_list(?1) ORDER BY id, seq"
		let rows = try await perform { db in
			try self.query(db, sql, bind: table.name) {
				(Int(sqlite3_column_int($0, 0)), Self.string($0, 1), Self.string($0, 2), Self.string($0, 3))
			}
		}
		return Dictionary(grouping: rows, by: \.0).sorted { $0.key < $1.key }.map { _, group in
			let from = group.map(\.2).joined(separator: ", ")
			let to = group.map(\.3).filter { !$0.isEmpty }.joined(separator: ", ")
			return SchemaObject(name: from, detail: "→ " + group[0].1 + (to.isEmpty ? "" : " (" + to + ")"), columns: group.map(\.2))
		}
	}

	public func triggers(of table: SchemaTable) async throws -> [SchemaObject] {
		let sql = "SELECT name, sql FROM sqlite_schema WHERE type = 'trigger' AND tbl_name = ?1 ORDER BY name COLLATE NOCASE"
		return try await perform { db in
			try self.query(db, sql, bind: table.name) {
				SchemaObject(name: Self.string($0, 0), detail: SchemaObject.triggerEvent(in: Self.string($0, 1)))
			}
		}
	}

	public func structures() async throws -> [TableStructure] {
		let tables = try await tables().filter { !$0.isView }
		return try await perform { db in
			var columns: [(String, SchemaColumn)] = [], keys: [(String, String, String, String, String)] = []
			var indexes: [(String, String, TableStructure.Index.Kind, String?)] = [], defaults: [(String, String, String)] = []
			for table in tables.map(\.name) {
				guard !self.isCancelled else { throw CancellationError() }
				columns += try self.query(db, Self.columnsSQL, bind: table) { (table, Self.column($0)) }
				let sql = "SELECT id, \"table\", \"from\", \"to\" FROM pragma_foreign_key_list(?1) ORDER BY id, seq"
				keys += try self.query(db, sql, bind: table) { row in
					// Written in any case, unlike the name of the table.
					let target = Self.string(row, 1), known = tables.first { $0.name.caseInsensitiveCompare(target) == .orderedSame }?.name
					return (table, Self.string(row, 0), Self.string(row, 2), known ?? target, Self.string(row, 3))
				}
				indexes += try self.query(db, """
				SELECT il.name, il."unique", ii.name FROM pragma_index_list(?1) il, pragma_index_info(il.name) ii
				WHERE il.origin <> 'pk' ORDER BY il.seq, ii.seqno
				""", bind: table) { row in
					(table, Self.string(row, 0), sqlite3_column_int(row, 1) != 0 ? .unique : .plain,
					 sqlite3_column_type(row, 2) == SQLITE_NULL ? nil : Self.string(row, 2))
				}
				defaults += try self.query(db, "SELECT name, dflt_value FROM pragma_table_xinfo(?1) WHERE dflt_value IS NOT NULL", bind: table) {
					(table, Self.string($0, 0), Self.string($0, 1))
				}
			}
			return TableStructure.assemble(tables, columns: columns, keys: keys, indexes: indexes, defaults: defaults)
		}
	}

	private func query<T>(_ db: OpaquePointer, _ sql: String, bind: String? = nil, row: (OpaquePointer) -> T) throws -> [T] {
		var statement: OpaquePointer?
		defer { sqlite3_finalize(statement) }
		guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure(db) }
		if let bind {
			let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
			guard sqlite3_bind_text(statement, 1, bind, -1, transient) == SQLITE_OK else { throw failure(db) }
		}
		var rows: [T] = []
		while true {
			switch sqlite3_step(statement) {
			case SQLITE_ROW: rows.append(row(statement))
			case SQLITE_DONE: return rows
			default: throw failure(db)
			}
		}
	}

	// MARK: Running statements

	public func run(_ sql: String, limit: Int) async throws -> QueryResult {
		// The C library would silently stop at a NUL.
		guard !sql.utf8.contains(0) else { throw DatabaseError(Strings.database.nulCharacter) }
		return try await perform(since: generation.withLock { $0 }) { db in
			var result = QueryResult()
			try sql.withCString { start in
				var next: UnsafePointer<CChar>? = start
				while let text = next, text.pointee != 0 {
					guard !self.isCancelled else { throw CancellationError() }
					var statement: OpaquePointer?
					defer { sqlite3_finalize(statement) }
					guard sqlite3_prepare_v2(db, text, -1, &statement, &next) == SQLITE_OK else { throw self.failure(db) }
					// Nil for blank text and comments.
					if let statement { try self.step(statement, db, limit: limit, into: &result) }
				}
			}
			result.inTransaction = sqlite3_get_autocommit(db) == 0
			return result
		}
	}

	private func step(_ statement: OpaquePointer, _ db: OpaquePointer, limit: Int, into result: inout QueryResult) throws {
		let readOnly = sqlite3_stmt_readonly(statement) != 0
		let count = sqlite3_column_count(statement)
		if count > 0 {
			result.columns = (0..<count).map { sqlite3_column_name(statement, $0).map { String(cString: $0) } ?? "" }
			result.rows = []
			result.truncated = false
		}
		let before = sqlite3_total_changes(db)
		var bytes = 0
		loop: while true {
			switch sqlite3_step(statement) {
			case SQLITE_ROW:
				if result.rows.count < limit && bytes < DatabaseLimits.resultBytes {
					result.rows.append((0..<count).map { Self.value(statement, $0, bytes: &bytes) })
				} else {
					result.truncated = true
					// A writing statement runs to its end, or its changes would be undone.
					if readOnly { break loop }
				}
			case SQLITE_DONE: break loop
			default: throw failure(db)
			}
		}
		if !readOnly {
			result.wrote = true
			// `sqlite3_changes` keeps the count of the last change, so ask only after one.
			if sqlite3_total_changes(db) != before { result.changes += Int(sqlite3_changes(db)) }
		}
	}

	private static func value(_ statement: OpaquePointer, _ column: Int32, bytes: inout Int) -> DatabaseValue {
		switch sqlite3_column_type(statement, column) {
		case SQLITE_NULL: return .null
		case SQLITE_INTEGER:
			bytes += 8
			return .integer(sqlite3_column_int64(statement, column))
		case SQLITE_FLOAT:
			bytes += 8
			return .real(sqlite3_column_double(statement, column))
		case SQLITE_BLOB: return .blob(Int(sqlite3_column_bytes(statement, column)))
		default:
			guard let pointer = sqlite3_column_text(statement, column) else { return .text("") }
			let length = Int(sqlite3_column_bytes(statement, column))
			let kept = min(length, DatabaseLimits.text)
			bytes += kept
			let text = String(decoding: UnsafeBufferPointer(start: pointer, count: kept), as: UTF8.self)
			return .text(kept < length ? text + "…" : text)
		}
	}

	private static func string(_ statement: OpaquePointer, _ column: Int32) -> String {
		sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
	}

	private static func message(_ db: OpaquePointer?) -> String {
		sqlite3_errmsg(db).map { String(cString: $0) } ?? "SQLite error"
	}

	private func failure(_ db: OpaquePointer) -> Error {
		sqlite3_errcode(db) == SQLITE_INTERRUPT ? CancellationError() : DatabaseError(Self.message(db))
	}

	public func selectAll(from table: SchemaTable) -> String {
		"SELECT * FROM \"" + table.name.replacingOccurrences(of: "\"", with: "\"\"") + "\";"
	}
}
