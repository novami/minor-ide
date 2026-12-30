import XCTest
@testable import MinorIDE

final class SchemaComparisonTests: XCTestCase {
	private func compare(_ migrations: String, _ database: String, _ dialect: SQLStatements.Dialect = .mysql) -> [String] {
		func schema(_ sql: String) -> MigrationSchema { MigrationSchema(folder: "db", files: [("db/1.sql", sql)], fallback: dialect) }
		return SchemaComparison.differences(schema(migrations), schema(database).structures, dialect: dialect).map {
			let what = switch $0.subject {
			case .table: ""
			case .column: "." + $0.columns.joined()
			case .key: " (" + $0.columns.joined(separator: ",") + ")"
			}
			return "\($0.kind) \($0.table.displayName)\(what)"
		}
	}

	func testFindsDifferences() {
		let found = compare("""
		CREATE TABLE users (id int NOT NULL PRIMARY KEY, name varchar(80) NOT NULL, phone varchar(20), Mail text);
		CREATE TABLE orders (id int PRIMARY KEY, user_id int, total decimal(12,2), FOREIGN KEY (user_id) REFERENCES users (id));
		CREATE TABLE invoices (id int);
		""", """
		CREATE TABLE users (id int NOT NULL PRIMARY KEY, name varchar(80), mail text, extra int);
		CREATE TABLE Orders (id int PRIMARY KEY, user_id int, total decimal(10,2));
		CREATE TABLE tmp (id int); CREATE TABLE phinxlog (id int);
		""")
		XCTAssertEqual(found, ["missing invoices", "missing orders (user_id)", "missing users.phone", "differs orders.total", "differs users.name",
		                       "extra tmp", "extra users.extra"])
	}

	/// What a server makes of the statements is the same as what is read from them.
	static func check(_ session: any DatabaseSession, _ dialect: SQLStatements.Dialect) async throws {
		let numbers = "small SMALLINT, i INT NOT NULL, big BIGINT, price DECIMAL(10, 2) DEFAULT 1, whole NUMERIC(5), ratio DOUBLE PRECISION, single REAL, done BOOLEAN NOT NULL"
		let sql = """
		CREATE TABLE c_main (id INTEGER NOT NULL PRIMARY KEY, \(numbers), name VARCHAR(20) NOT NULL, letter CHAR, body TEXT, born DATE, at TIME, since TIMESTAMP(6) NULL);
		CREATE TABLE c_other (a INTEGER NOT NULL, b INTEGER NOT NULL, main_id INTEGER, PRIMARY KEY (a, b), FOREIGN KEY (main_id) REFERENCES c_main (id));
		"""
		let drop = "DROP TABLE IF EXISTS c_other; DROP TABLE IF EXISTS c_main;"
		_ = try await session.run(drop + sql, limit: 1)
		let migrations = MigrationSchema(folder: "", files: [("1.sql", sql)], fallback: dialect)
		let same = try await session.structures().filter { $0.table.name.hasPrefix("c_") }
		XCTAssertEqual(same.count, 2)
		XCTAssertEqual(SchemaComparison.differences(migrations, same, dialect: dialect), [])
		_ = try await session.run("DROP TABLE c_other; ALTER TABLE c_main ADD COLUMN more INTEGER;", limit: 1)
		let other = try await session.structures().filter { $0.table.name.hasPrefix("c_") }
		XCTAssertEqual(SchemaComparison.differences(migrations, other, dialect: dialect).map(\.kind), [.missing, .extra])
		_ = try await session.run(drop, limit: 1)
	}

	func testMatchesSQLite() async throws {
		let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
		defer { try? FileManager.default.removeItem(at: url) }
		try SQLiteSession.create(at: url)
		let session = try await SQLiteSession.open(path: url.path, writable: true)
		defer { session.close() }
		try await Self.check(session, .sqlite)
	}

	func testSaysNothingOfWhatIsNotCertain() {
		// The first change is not understood, the second is of a table that the files do not create.
		let found = compare("CREATE TABLE a (id int); ALTER TABLE a FROB x; ALTER TABLE b ADD y int; CREATE TABLE c (id int);",
		                    "CREATE TABLE a (id text); CREATE TABLE b (id int); CREATE TABLE c (id int); CREATE TABLE d (id int);")
		XCTAssertEqual(found, ["unsure a", "unsure b", "unsure d"])
		let keys = compare("CREATE TABLE u (id int); CREATE TABLE a (u int, FOREIGN KEY (u) REFERENCES u (id)); ALTER TABLE a DROP FOREIGN KEY other;",
		                   "CREATE TABLE u (id int); CREATE TABLE a (u int);")
		XCTAssertEqual(keys, [])
	}

	func testKnowsTheNamesOfATypeApart() {
		func check(_ dialect: SQLStatements.Dialect, same: [(String, String)], other: [(String, String)], line: UInt = #line) {
			for (one, two) in same { XCTAssertTrue(SchemaComparison.isSameType(one, two, dialect), "\(one) = \(two)", line: line) }
			for (one, two) in other { XCTAssertFalse(SchemaComparison.isSameType(one, two, dialect), "\(one) ≠ \(two)", line: line) }
		}
		check(.mysql, same: [
			("INT", "int(11)"), ("integer unsigned", "int(10) unsigned"), ("bool", "tinyint(1)"), ("decimal(10, 2)", "decimal(10,2)"), ("numeric", "decimal(10,0)"),
			("json", "longtext"), ("ENUM('A', 'b')", "enum('A','b')"), ("nvarchar(20)", "varchar(20)"), ("char", "char(1)"), ("double precision", "double"),
			("int(5) zerofill", "int(5) unsigned zerofill"), ("text(1000)", "text"), ("datetime(0)", "datetime"), ("binary(16)", "binary(16)"), ("binary", "binary(1)"),
			("serial", "bigint(20) unsigned"), ("int signed", "int"),
		], other: [
			("int", "bigint"), ("int", "int unsigned"), ("varchar(20)", "varchar(21)"), ("enum('a')", "enum('A')"), ("decimal(10,2)", "decimal(12,2)"), ("text", "longtext"),
			("datetime", "datetime(6)"), ("binary(16)", "varbinary(16)"),
		])
		check(.postgresql, same: [
			("int", "integer"), ("bigserial", "bigint"), ("varchar(5)", "character varying(5)"), ("timestamptz", "timestamp with time zone"),
			("timestamp(6)", "timestamp(6) without time zone"), ("timestamptz(3)", "timestamp(3) with time zone"), ("decimal(10)", "numeric(10,0)"),
			("float", "double precision"), ("bool", "boolean"), ("varchar(5)[]", "character varying(5)[]"), ("int[]", "integer[]"), ("public.mood", "mood"), ("char(2)", "character(2)"),
		], other: [("int", "bigint"), ("timestamp", "timestamptz"), ("text", "text[]"), ("numeric", "numeric(10,2)"), ("varchar", "text")])
		check(.sqlite, same: [("INTEGER", "integer"), ("DECIMAL(10, 2)", "decimal(10,2)")], other: [("int", "integer")])
	}
}
