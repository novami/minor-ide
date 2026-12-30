import Foundation
import XCTest
@testable import MinorIDE

final class MySQLProtocolTests: XCTestCase {
	func testSplitsStatements() {
		let sql = """
		-- first; comment
		SELECT 'a;\\';b', `c;d` # e;
		;
		/* ; */
		DELIMITER $$
		CREATE PROCEDURE p() BEGIN SELECT 1; END $$
		DELIMITER ;
		/*! SET @a = 1 */; -- end
		"""
		let texts = SQLStatements.mysqlTexts(in: sql)
		XCTAssertEqual(texts.count, 3)
		XCTAssertTrue(texts[0].hasSuffix("SELECT 'a;\\';b', `c;d` # e;"))
		XCTAssertEqual(Array(texts.dropFirst()), ["CREATE PROCEDURE p() BEGIN SELECT 1; END", "/*! SET @a = 1 */"])
		let routine = SQLStatements.statement(in: sql, at: sql.utf8.count - 60, dialect: .mysql)
		XCTAssertEqual(SQLStatements.mysqlTexts(in: routine ?? ""), ["CREATE PROCEDURE p() BEGIN SELECT 1; END"])
		XCTAssertEqual(SQLStatements.keyword(of: "/* x */ (Select 1)"), "select")
	}

	func testReadsTextRows() throws {
		func column(_ name: String, charset: UInt8, type: UInt8) throws -> MySQLProtocol.Column {
			var payload: [UInt8] = []
			for text in ["def", "", "", "", name, name] { payload += [UInt8(text.utf8.count)] + Array(text.utf8) }
			payload += [12, charset, 0, 0, 0, 0, 0, type, 0, 0, 0, 0, 0]
			return try MySQLProtocol.Column(payload)
		}
		let columns = [try column("i", charset: 63, type: 8), try column("b", charset: 63, type: 252),
		               try column("t", charset: 45, type: 253)]
		var size = 0
		let row = try MySQLProtocol.row([2, 0x34, 0x32, 3, 0, 1, 2, 0xFB], columns: columns, size: &size)
		XCTAssertEqual(row, [.integer(42), .blob(3), .null])
		XCTAssertThrowsError(try MySQLProtocol.row([9, 0x34], columns: columns, size: &size))
	}
}

/// Against a running server. Skipped unless `TEST_RUNNER_MINORIDE_MYSQL` is
/// `port|user|password|database`, optionally with `TEST_RUNNER_MINORIDE_MYSQL_CA`.
final class MySQLSessionTests: XCTestCase {
	private func options() throws -> ServerOptions {
		let environment = ProcessInfo.processInfo.environment
		let parts = environment["MINORIDE_MYSQL"]?.components(separatedBy: "|") ?? []
		try XCTSkipUnless(parts.count == 4, "No MySQL server configured")
		return ServerOptions(host: "127.0.0.1", port: Int(parts[0]) ?? 0, user: parts[1], password: parts[2], database: parts[3])
	}

	private func expectError(_ session: MySQLSession, _ sql: String, line: UInt = #line) async {
		do {
			_ = try await session.run(sql, limit: 1)
			XCTFail(sql, line: line)
		} catch is DatabaseError {
		} catch {
			XCTFail("\(error)", line: line)
		}
	}

	func testRunsStatementsAndReadsSchema() async throws {
		let session = try await MySQLSession.open(options(), writable: true)
		defer { session.close() }
		let written = try await session.run("""
		DROP TABLE IF EXISTS `a``b`;
		CREATE TABLE `a``b` (id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(20) NOT NULL, data BLOB, price DECIMAL(6,2));
		INSERT INTO `a``b` (name, data, price) VALUES ('žluť', x'0102', 1.50), ('y', NULL, NULL), ('z', NULL, NULL);
		""", limit: 10)
		XCTAssertEqual(written.changes, 3)
		XCTAssertTrue(written.wrote)

		let tables = try await session.tables()
		let table = try XCTUnwrap(tables.first { $0.name == "a`b" })
		let columns = try await session.columns(of: table)
		XCTAssertEqual(columns.map(\.name), ["id", "name", "data", "price"])
		XCTAssertTrue(columns[0].primaryKey)
		XCTAssertTrue(columns[1].notNull)
		XCTAssertEqual(columns[1].type.lowercased(), "varchar(20)")

		let read = try await session.run(session.selectAll(from: table), limit: 2)
		XCTAssertEqual(read.rows, [[.integer(1), .text("žluť"), .blob(2), .text("1.50")], [.integer(2), .text("y"), .null, .null]])
		XCTAssertTrue(read.truncated)
		XCTAssertFalse(read.wrote)

		await expectError(session, "SELECT * FROM missing")
		// A row split over several packets, or NULL where the server does not allow it.
		let big = try await session.run("BEGIN; SELECT REPEAT('x', 17000000) AS big", limit: 1)
		XCTAssertTrue(big.inTransaction)
		XCTAssertEqual(big.rows.count, 1)
	}

	func testExplainsWithoutRunning() async throws {
		let session = try await MySQLSession.open(options(), writable: true)
		defer { session.close() }
		_ = try await session.run("DROP TABLE IF EXISTS p; CREATE TABLE p (id INT PRIMARY KEY, a INT, KEY by_a (a)); INSERT INTO p VALUES (1, 1), (2, 2), (3, 3);", limit: 1)
		let question = try XCTUnwrap(QueryPlan.question(for: "DELETE FROM p WHERE id = 1;", dialect: .mysql))
		let result = try await session.run(question, limit: 10)
		XCTAssertEqual(QueryPlan(result, dialect: .mysql).steps.map(\.table), ["p"])
		XCTAssertFalse(result.wrote)
		let count = try await session.run("SELECT COUNT(*) FROM p", limit: 1).rows
		XCTAssertEqual(count, [[.integer(3)]])
	}

	func testReadsTheDiagram() async throws {
		let session = try await MySQLSession.open(options(), writable: true)
		defer { session.close() }
		try await TableDiagramTests.check(session)
		try await SchemaComparisonTests.check(session, .mysql)
		try await PHPDatabaseRowsTests.check(session, .mysql, moment: "DATETIME")
	}

	func testCancelStopsTheStatementOnly() async throws {
		let session = try await MySQLSession.open(options(), writable: true)
		defer { session.close() }
		for sql in ["SELECT SLEEP(30)", "SELECT a.table_name FROM information_schema.columns a, information_schema.columns b, information_schema.columns c"] {
			let started = ContinuousClock.now
			let task = Task { try await session.run(sql, limit: 1) }
			try await Task.sleep(for: .milliseconds(500))
			session.cancel()
			do {
				_ = try await task.value
				XCTFail(sql)
			} catch is CancellationError {}
			XCTAssertLessThan(ContinuousClock.now - started, .seconds(12))
		}
		let next = try await session.run("SELECT 1", limit: 1)
		XCTAssertEqual(next.rows, [[.integer(1)]])
	}

	func testReadOnlySessionCannotWrite() async throws {
		let writer = try await MySQLSession.open(options(), writable: true)
		defer { writer.close() }
		_ = try await writer.run("DROP TABLE IF EXISTS ro; CREATE TABLE ro (a INT)", limit: 1)
		let session = try await MySQLSession.open(options(), writable: false)
		defer { session.close() }
		for sql in [
			"INSERT INTO ro VALUES (1)", "CREATE TABLE ro2 (a INT)", "DROP TABLE ro", "TRUNCATE ro",
			"SET SESSION TRANSACTION READ WRITE; INSERT INTO ro VALUES (1)",
			"SET @@transaction_read_only = 0; INSERT INTO ro VALUES (1)",
			"SET TRANSACTION READ WRITE; INSERT INTO ro VALUES (1)",
			"SET TRANSACTION READ WRITE; BEGIN; INSERT INTO ro VALUES (1); COMMIT",
			"START TRANSACTION READ WRITE; INSERT INTO ro VALUES (1); COMMIT",
			"BEGIN; SET SESSION TRANSACTION READ WRITE; INSERT INTO ro VALUES (1); COMMIT",
		] {
			await expectError(session, sql)
			_ = try await session.run("ROLLBACK", limit: 1)
		}
		let count = try await writer.run("SELECT COUNT(*) FROM ro", limit: 1)
		XCTAssertEqual(count.rows, [[.integer(0)]])
	}

	/// `localhost.` reaches this Mac but counts as any other host: the test server has no
	/// certificate the system trusts.
	func testRefusesAnUnverifiedServerElsewhere() async throws {
		var options = try options()
		options.host = "localhost."
		do {
			try await MySQLSession.open(options, writable: true).close()
			XCTFail("An unverified server was accepted")
		} catch let error as DatabaseError {
			print("refused:", error.message)
		}
	}

	func testVerifiesTheCertificate() async throws {
		var options = try options()
		guard let ca = ProcessInfo.processInfo.environment["MINORIDE_MYSQL_CA"], !ca.isEmpty else {
			throw XCTSkip("No certificates configured")
		}
		options.caFile = ca + "/ca.pem"
		for host in ["localhost", "127.0.0.1"] {
			options.host = host
			let session = try await MySQLSession.open(options, writable: true)
			let cipher = try await session.run("SHOW STATUS LIKE 'Ssl_cipher'", limit: 1)
			XCTAssertNotEqual(cipher.rows.first?.last, .text(""))
			session.close()
		}
		options.caFile = ca + "/other.pem"
		do {
			try await MySQLSession.open(options, writable: true).close()
			XCTFail("An unknown authority was accepted")
		} catch is DatabaseError {}
	}
}
