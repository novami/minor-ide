import Foundation
import XCTest
@testable import MinorIDE

final class SQLiteSessionTests: XCTestCase {
	private var dir: URL!
	private var path: String { dir.appendingPathComponent("test.sqlite").path }

	override func setUp() async throws {
		dir = FileManager.default.temporaryDirectory.appendingPathComponent("sqlite-" + UUID().uuidString)
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		// An empty file is an empty database.
		try Data().write(to: URL(fileURLWithPath: path))
	}

	override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

	func testRunsStatementsAndReadsSchema() async throws {
		let session = try await SQLiteSession.open(path: path, writable: true)
		defer { session.close() }
		let written = try await session.run("""
		CREATE TABLE "a""b" (id INTEGER PRIMARY KEY, name TEXT NOT NULL, data BLOB);
		INSERT INTO "a""b" (name, data) VALUES ('x', x'0102'), ('y', NULL), ('z', NULL); -- done
		""", limit: 10)
		XCTAssertEqual(written.changes, 3)
		XCTAssertTrue(written.wrote)
		XCTAssertTrue(written.columns.isEmpty)

		let tables = try await session.tables()
		XCTAssertEqual(tables, [SchemaTable(name: "a\"b", isView: false)])
		let columns = try await session.columns(of: tables[0])
		XCTAssertEqual(columns.map(\.name), ["id", "name", "data"])
		XCTAssertTrue(columns[0].primaryKey)
		XCTAssertTrue(columns[1].notNull)

		let read = try await session.run(session.selectAll(from: tables[0]), limit: 2)
		XCTAssertEqual(read.rows, [[.integer(1), .text("x"), .blob(2)], [.integer(2), .text("y"), .null]])
		XCTAssertTrue(read.truncated)
		XCTAssertFalse(read.wrote)

		// A writing statement cut at the limit still changes every row.
		let returned = try await session.run("UPDATE \"a\"\"b\" SET name = 'n' RETURNING id", limit: 1)
		XCTAssertEqual(returned.rows.count, 1)
		XCTAssertEqual(returned.changes, 3)
		let count = try await session.run("SELECT count(*) FROM \"a\"\"b\" WHERE name = 'n'", limit: 1)
		XCTAssertEqual(count.rows, [[.integer(3)]])

		let begun = try await session.run("BEGIN", limit: 1)
		XCTAssertTrue(begun.inTransaction)
	}

	func testReadsIndexesForeignKeysAndTriggers() async throws {
		let session = try await SQLiteSession.open(path: path, writable: true)
		defer { session.close() }
		_ = try await session.run("""
		CREATE TABLE p (id INTEGER PRIMARY KEY);
		CREATE TABLE c (id INTEGER PRIMARY KEY, p_id INTEGER REFERENCES p(id), a TEXT, b TEXT);
		CREATE UNIQUE INDEX c_ab ON c (a, b);
		CREATE TRIGGER c_log AFTER INSERT ON c BEGIN SELECT 1; END;
		""", limit: 1)
		let table = SchemaTable(name: "c")
		let indexes = try await session.indexes(of: table)
		XCTAssertEqual(indexes.first { $0.name == "c_ab" }?.detail, "UNIQUE  a, b")
		let keys = try await session.foreignKeys(of: table)
		XCTAssertEqual(keys, [SchemaObject(name: "p_id", detail: "→ p (id)", columns: ["p_id"])])
		XCTAssertEqual(SchemaObject.keyColumns(in: "FOREIGN KEY (a, \"B\") REFERENCES t(x, y)"), ["a", "B"])
		let triggers = try await session.triggers(of: table)
		XCTAssertEqual(triggers, [SchemaObject(name: "c_log", detail: "AFTER INSERT")])
	}

	func testReadOnlySessionCannotWrite() async throws {
		let session = try await SQLiteSession.open(path: path, writable: false)
		defer { session.close() }
		let other = dir.appendingPathComponent("other.sqlite").path
		for sql in ["CREATE TABLE t (a)", "ATTACH '\(other)' AS o", "VACUUM INTO '\(other)'"] {
			do {
				_ = try await session.run(sql, limit: 1)
				XCTFail(sql)
			} catch is DatabaseError {}
		}
		XCTAssertFalse(FileManager.default.fileExists(atPath: other))
	}

	func testRefusesMissingAndForeignFiles() async throws {
		try Data(repeating: 65, count: 4096).write(to: dir.appendingPathComponent("text"))
		for name in ["missing", "text"] {
			do {
				_ = try await SQLiteSession.open(path: dir.appendingPathComponent(name).path, writable: true)
				XCTFail(name)
			} catch is DatabaseError {}
		}
		XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("missing").path))
	}

	func testCancelStopsTheRunningStatementOnly() async throws {
		let session = try await SQLiteSession.open(path: path, writable: false)
		defer { session.close() }
		let endless = Task {
			try await session.run("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT count(*) FROM n", limit: 1)
		}
		try await Task.sleep(for: .milliseconds(100))
		session.cancel()
		do {
			_ = try await endless.value
			XCTFail("not cancelled")
		} catch is CancellationError {}
		let after = try await session.run("SELECT 1", limit: 1)
		XCTAssertEqual(after.rows, [[.integer(1)]])
	}

	func testCreatesOnlyNewDatabases() async throws {
		let url = dir.appendingPathComponent("new.sqlite")
		try SQLiteSession.create(at: url)
		let session = try await SQLiteSession.open(path: url.path, writable: true)
		defer { session.close() }
		_ = try await session.run("CREATE TABLE t (a)", limit: 1)
		XCTAssertThrowsError(try SQLiteSession.create(at: url))
		XCTAssertGreaterThan(try Data(contentsOf: url).count, 0)
		let orphan = dir.appendingPathComponent("gone.sqlite")
		try Data([1]).write(to: URL(fileURLWithPath: orphan.path + "-journal"))
		XCTAssertThrowsError(try SQLiteSession.create(at: orphan))
	}

	func testFindsTheStatementAtTheCursor() {
		let sql = "SELECT ';';\n-- note; here\nCREATE TRIGGER t AFTER INSERT ON a BEGIN DELETE FROM b; END; \nSELECT 2\n-- end"
		XCTAssertEqual(SQLStatements.ranges(in: sql).count, 3)
		XCTAssertEqual(SQLStatements.statement(in: sql, at: 3), "SELECT ';';")
		XCTAssertEqual(SQLStatements.statement(in: sql, at: 11), "SELECT ';';")
		XCTAssertEqual(SQLStatements.statement(in: sql, at: 50)?.hasSuffix("END;"), true)
		XCTAssertEqual(SQLStatements.statement(in: sql, at: sql.utf8.count), "SELECT 2\n-- end")
		XCTAssertEqual(SQLStatements.statement(in: "SELECT 1; -- x", at: 14), "SELECT 1;")
		XCTAssertNil(SQLStatements.statement(in: " -- nothing", at: 2))
	}

	/// Semicolons in an open comment, and a very long delimiter, split in linear time.
	func testHostileScriptsSplitQuickly() {
		let start = Date()
		let comment = "SELECT 1;\n/*" + String(repeating: ";", count: 200_000)
		XCTAssertEqual(SQLStatements.ranges(in: comment).count, 1) // the open comment is no statement
		let delimiter = "DELIMITER " + String(repeating: "x", count: 100_000) + "\nSELECT 1;" + String(repeating: "a", count: 100_000)
		XCTAssertEqual(SQLStatements.ranges(in: delimiter, dialect: .mysql).count, 2)
		XCTAssertLessThan(Date().timeIntervalSince(start), 2)
	}
}
