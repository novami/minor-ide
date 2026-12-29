import XCTest
@testable import MinorIDE

final class QueryPlanTests: XCTestCase {
	func testAsksOnlyForOneStatement() {
		XCTAssertEqual(QueryPlan.question(for: "SELECT 1;", dialect: .sqlite), "EXPLAIN QUERY PLAN SELECT 1;")
		XCTAssertEqual(QueryPlan.question(for: "-- a; b\n(SELECT 1)", dialect: .postgresql), "EXPLAIN -- a; b\n(SELECT 1)")
		XCTAssertEqual(QueryPlan.question(for: "UPDATE a SET b = ';'", dialect: .mysql), "EXPLAIN FORMAT=TRADITIONAL UPDATE a SET b = ';'")
		// Nothing that would run.
		for sql in ["SELECT 1; DELETE FROM a", "DROP TABLE a", "ANALYZE SELECT 1", "ANALYZE DELETE FROM a", "(ANALYZE) DELETE FROM a", "", "-- x"] {
			for dialect in [SQLStatements.Dialect.sqlite, .mysql, .postgresql] { XCTAssertNil(QueryPlan.question(for: sql, dialect: dialect), sql) }
		}
	}

	/// Answers of MariaDB 12.3.
	func testReadsMariaDB() {
		func row(_ values: String) -> [DatabaseValue] {
			values.components(separatedBy: "|").map { $0 == "NULL" ? .null : Int64($0).map { .integer($0) } ?? .text($0) }
		}
		let result = QueryResult(columns: ["id", "select_type", "table", "type", "possible_keys", "key", "key_len", "ref", "rows", "Extra"], rows: [
			row("1|SIMPLE|o|ALL|by_user|NULL|NULL|NULL|20033|Using where"), row("1|SIMPLE|u|eq_ref|PRIMARY|PRIMARY|4|plan.o.user_id|1|"),
			row("1|PRIMARY|<derived2>|ALL|NULL|NULL|NULL|NULL|5008|"), row("2|DERIVED|orders|index|NULL|by_user|5|NULL|20033|Using index"),
			row("1|SIMPLE|orders|index|NULL|PRIMARY|4|NULL|20033|Using where"), row("1|SIMPLE|small|ALL|NULL|NULL|NULL|NULL|3|"),
			row("1|SIMPLE|NULL|NULL|NULL|NULL|NULL|NULL|NULL|No tables used"),
		])
		let plan = QueryPlan(result, dialect: .mysql)
		XCTAssertEqual(plan.steps.map(\.access), [.wholeTable, .lookup, .wholeTable, .wholeIndex, .wholeTable, .wholeTable, .other("No tables used")])
		XCTAssertEqual(plan.costlyTables, ["o", "orders"])
		XCTAssertEqual(plan.steps[3], .init(access: .wholeIndex, table: "orders", index: "by_user", rows: 20033, note: "DERIVED · Using index"))
	}

	func testReadsPostgreSQL() {
		let text = """
		Hash Join  (cost=230.47..713.98 rows=101 width=488)
		  Hash Cond: (t2.unique2 = t1.unique2)
		  ->  Seq Scan on public.tenk2 t2  (cost=0.00..445.00 rows=10000 width=244)
		  ->  Hash  (cost=229.20..229.20 rows=101 width=244)
		        ->  Bitmap Heap Scan on "my table" t1  (cost=5.07..229.20 rows=101 width=244)
		              Recheck Cond: (unique1 < 100)
		              ->  Bitmap Index Scan on tenk1_unique1  (cost=0.00..5.04 rows=101 width=0)
		                    Index Cond: (unique1 < 100)
		  ->  Index Scan using tenk2_unique2 on tenk2 t3  (cost=0.29..7.91 rows=1 width=244)
		  ->  Parallel Seq Scan on small  (cost=0.00..1.05 rows=1 width=4)
		JIT:
		"""
		let plan = QueryPlan(QueryResult(columns: ["QUERY PLAN"], rows: text.components(separatedBy: "\n").map { [.text($0)] }), dialect: .postgresql)
		XCTAssertEqual(plan.steps.map(\.depth), [0, 1, 1, 2, 3, 1, 1])
		XCTAssertEqual(plan.steps.map(\.access), [
			.other("Hash Join"), .wholeTable, .other("Hash"), .other("Bitmap Heap Scan"), .lookup, .lookup, .wholeTable,
		])
		XCTAssertEqual(plan.costlyTables, ["public.tenk2"])
		XCTAssertEqual(plan.steps[0].note, "Hash Cond: (t2.unique2 = t1.unique2)")
		XCTAssertEqual(plan.steps[3].table, "my table")
		XCTAssertEqual(plan.steps[4], .init(depth: 3, access: .lookup, index: "tenk1_unique1", rows: 101, note: "Index Cond: (unique1 < 100)"))
		XCTAssertEqual(plan.steps[5].index, "tenk2_unique2")
	}

	func testReadsSQLite() async throws {
		let file = FileManager.default.temporaryDirectory.appendingPathComponent("plan-" + UUID().uuidString)
		XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: nil))
		defer { try? FileManager.default.removeItem(at: file) }
		let session = try await SQLiteSession.open(path: file.path, writable: true)
		defer { session.close() }
		_ = try await session.run("""
		CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT); CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INT, note TEXT);
		CREATE INDEX by_user ON orders (user_id); INSERT INTO users VALUES (1, 'a');
		""", limit: 1)
		func plan(_ sql: String) async throws -> QueryPlan {
			let question = try XCTUnwrap(QueryPlan.question(for: sql, dialect: .sqlite))
			return QueryPlan(try await session.run(question, limit: 100), of: sql, dialect: .sqlite)
		}
		var found = try await plan("SELECT * FROM orders o JOIN users u ON u.id = o.user_id WHERE o.note = 'a'")
		XCTAssertEqual(found.steps.map(\.access), [.wholeTable, .single])
		XCTAssertEqual(found.steps.map(\.index), ["", "PRIMARY KEY"])
		XCTAssertEqual(found.costlyTables, ["orders"])
		XCTAssertEqual(found.steps.map(\.alias), ["o", "u"])
		found = try await plan("SELECT * FROM orders WHERE user_id = 1")
		XCTAssertEqual(found.steps, [.init(access: .lookup, table: "orders", index: "by_user", note: "(user_id=?)")])
		found = try await plan("SELECT * FROM orders WHERE user_id > 1")
		XCTAssertEqual(found.steps.map(\.access), [.range])
		// The statement did not run.
		found = try await plan("DELETE FROM users")
		let rows = try await session.run("SELECT * FROM users", limit: 5).rows
		XCTAssertEqual(rows.count, 1)
	}
}
