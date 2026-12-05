import XCTest
@testable import MinorIDE

final class TableEditTests: XCTestCase {
	private let columns = [SchemaColumn(name: "id", type: "integer", notNull: true, primaryKey: true),
	                       SchemaColumn(name: "na\"me", type: "text", notNull: false, primaryKey: false)]
	private let table = SchemaTable(name: "t")

	func testStatementsUseHexValues() throws {
		var changes = TableChanges()
		changes.updates[0] = [1: .text("a'b")]
		changes.deletes = [1]
		changes.inserts = [[nil, .text("x")], [nil, nil]]
		let rows: [[DatabaseValue]] = [[.integer(1), .text("o")], [.integer(2), .null]]
		let sqlite = try TableEdit.statements(for: changes, table: table, columns: columns, rows: rows, dialect: .sqlite).map(\.sql)
		XCTAssertEqual(sqlite, [
			"UPDATE \"t\" SET \"na\"\"me\" = CAST(X'612762' AS TEXT) WHERE \"id\" = 1;",
			"DELETE FROM \"t\" WHERE \"id\" = 2;",
			"INSERT INTO \"t\" (\"na\"\"me\") VALUES (CAST(X'78' AS TEXT));",
			"INSERT INTO \"t\" DEFAULT VALUES;",
		])
		let mysql = try TableEdit.statements(for: changes, table: table, columns: columns, rows: rows, dialect: .mysql).map(\.sql)
		XCTAssertEqual(mysql[0], "UPDATE `t` SET `na\"me` = CONVERT(X'612762' USING utf8mb4) WHERE `id` = 1;")
		XCTAssertEqual(mysql[3], "INSERT INTO `t` () VALUES ();")
		let postgres = try TableEdit.statements(for: changes, table: table, columns: columns, rows: rows, dialect: .postgresql).map(\.sql)
		XCTAssertEqual(postgres[0], "UPDATE \"public\".\"t\" SET \"na\"\"me\" = convert_from(decode('612762', 'hex'), 'UTF8') WHERE \"id\" = 1;")
	}

	func testRefusesWhatCannotBeWrittenBack() {
		var changes = TableChanges()
		changes.updates[0] = [1: .text("x")]
		let blob: [[DatabaseValue]] = [[.integer(1), .blob(3)]]
		XCTAssertThrowsError(try TableEdit.statements(for: changes, table: table, columns: columns, rows: blob, dialect: .sqlite))
		let odd = [columns[0], SchemaColumn(name: "v", type: "int); drop table t; --", notNull: false, primaryKey: false)]
		changes.updates[0] = [1: .text("1")]
		XCTAssertThrowsError(try TableEdit.statements(for: changes, table: table, columns: odd, rows: [[.integer(1), .null]], dialect: .postgresql))
		XCTAssertFalse(TableEdit.isEditable(result: ["id"], columns: columns))
		XCTAssertFalse(TableEdit.isEditable(result: ["a"], columns: [SchemaColumn(name: "a", type: "", notNull: false, primaryKey: false)]))
	}

	func testAppliesToSQLiteInOneTransaction() async throws {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("edit-" + UUID().uuidString)
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }
		let path = dir.appendingPathComponent("t.sqlite").path
		try Data().write(to: URL(fileURLWithPath: path))
		let session = try await SQLiteSession.open(path: path, writable: true)
		defer { session.close() }
		_ = try await session.run("CREATE TABLE t (id INTEGER PRIMARY KEY, n TEXT); INSERT INTO t VALUES (1, 'a'), (2, 'b');", limit: 1)
		let schema = try await session.columns(of: SchemaTable(name: "t"))
		let rows = try await session.run("SELECT * FROM t", limit: 10).rows

		var changes = TableChanges()
		changes.updates[0] = [1: .text("it's \"new\"\\")]
		changes.deletes = [1]
		changes.inserts = [[.text("7"), .null]]
		let statements = try TableEdit.statements(for: changes, table: SchemaTable(name: "t"), columns: schema, rows: rows, dialect: .sqlite)
		try await TableEdit.apply(statements, on: session)
		let after = try await session.run("SELECT * FROM t ORDER BY id", limit: 10).rows
		XCTAssertEqual(after, [[.integer(1), .text("it's \"new\"\\")], [.integer(7), .null]])

		// A statement that finds no row to delete undoes the others.
		var stale = TableChanges()
		stale.updates[0] = [1: .text("lost")]
		stale.deletes = [1]
		let old = try TableEdit.statements(for: stale, table: SchemaTable(name: "t"), columns: schema, rows: rows, dialect: .sqlite)
		do {
			try await TableEdit.apply(old, on: session)
			XCTFail("the row 2 is gone")
		} catch {}
		let kept = try await session.run("SELECT n FROM t WHERE id = 1", limit: 1).rows
		XCTAssertEqual(kept, [[.text("it's \"new\"\\")]])
	}
}
