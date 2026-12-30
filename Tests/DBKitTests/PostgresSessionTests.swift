import Foundation
import XCTest
@testable import MinorIDE

final class PostgresProtocolTests: XCTestCase {
	func testSplitsStatements() {
		let sql = """
		-- first; comment
		SELECT 'a;'';b', E'\\';', "c;d" /* ; /* ; */ ; */;
		;
		CREATE FUNCTION f() RETURNS int AS $body$ SELECT 1; $body$ LANGUAGE sql;
		CREATE OR REPLACE PROCEDURE p() BEGIN ATOMIC SELECT CASE WHEN true THEN 1 END; SELECT 2; END;
		CREATE RULE r AS ON INSERT TO t DO ALSO (SELECT 1; SELECT 2);
		SELECT a$$b, $1; SELECT $$;$$ -- end
		"""
		let texts = SQLStatements.postgresTexts(in: sql)
		XCTAssertEqual(texts.count, 6)
		XCTAssertTrue(texts[0].hasSuffix("/* ; /* ; */ ; */;"))
		XCTAssertTrue(texts[1].hasSuffix("LANGUAGE sql;"))
		XCTAssertTrue(texts[2].hasSuffix("SELECT 2; END;"))
		XCTAssertTrue(texts[3].hasSuffix("SELECT 2);"))
		XCTAssertEqual(texts[4], "SELECT a$$b, $1;")
		XCTAssertEqual(texts[5], "SELECT $$;$$ -- end")
	}

	/// The example of RFC 7677.
	func testProvesThePassword() throws {
		var scram = PostgresSCRAM(password: "pencil", nonce: "rOprNGfwEbeRWgbNEkqO", user: "user")
		let nonce = "rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0"
		let answer = try scram.clientFinal(serverFirst: "r=\(nonce),s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096")
		XCTAssertEqual(answer, "c=biws,r=\(nonce),p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=")
		XCTAssertTrue(scram.verifies(serverFinal: "v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4="))
		XCTAssertFalse(scram.verifies(serverFinal: "v=AAAATRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4="))
		var other = PostgresSCRAM(password: "pencil", nonce: "abc")
		XCTAssertThrowsError(try other.clientFinal(serverFirst: "r=xyz,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096"))
	}

	func testReadsTextRows() throws {
		let columns = [PostgresProtocol.Column(name: "i", kind: .integer), PostgresProtocol.Column(name: "b", kind: .binary),
		               PostgresProtocol.Column(name: "n", kind: .text)]
		func value(_ text: String) -> [UInt8] { PostgresProtocol.int32(UInt32(text.utf8.count)) + Array(text.utf8) }
		var size = 0
		let cut = PostgresProtocol.int16(3) + value("42") + PostgresProtocol.int32(9)
		XCTAssertThrowsError(try PostgresProtocol.row(cut, columns: columns, size: &size))
		let row = try PostgresProtocol.row(PostgresProtocol.int16(3) + value("42") + value("\\x0102") + [255, 255, 255, 255],
		                                   columns: columns, size: &size)
		XCTAssertEqual(row, [.integer(42), .blob(2), .null])
	}
}

/// Against a running server. Skipped unless `TEST_RUNNER_MINORIDE_POSTGRES` is
/// `port|user|password|database`, optionally with `TEST_RUNNER_MINORIDE_POSTGRES_CA`.
final class PostgresSessionTests: XCTestCase {
	private func options() throws -> ServerOptions {
		let environment = ProcessInfo.processInfo.environment
		let parts = environment["MINORIDE_POSTGRES"]?.components(separatedBy: "|") ?? []
		try XCTSkipUnless(parts.count == 4, "No PostgreSQL server configured")
		return ServerOptions(host: "127.0.0.1", port: Int(parts[0]) ?? 0, user: parts[1], password: parts[2], database: parts[3])
	}

	private func expectError(_ session: PostgresSession, _ sql: String, line: UInt = #line) async {
		do {
			_ = try await session.run(sql, limit: 1)
			XCTFail(sql, line: line)
		} catch is DatabaseError {
		} catch {
			XCTFail("\(error)", line: line)
		}
	}

	func testRunsStatementsAndReadsSchema() async throws {
		let session = try await PostgresSession.open(options(), writable: true)
		defer { session.close() }
		let written = try await session.run("""
		DROP TABLE IF EXISTS "a""b";
		CREATE TABLE "a""b" (id serial PRIMARY KEY, name varchar(20) NOT NULL, data bytea, price numeric(6,2));
		INSERT INTO "a""b" (name, data, price) VALUES ('žluť', '\\x0102', 1.50), ('y', NULL, NULL), ('z', NULL, NULL);
		""", limit: 10)
		XCTAssertEqual(written.changes, 3)
		XCTAssertTrue(written.wrote)

		let tables = try await session.tables()
		let table = try XCTUnwrap(tables.first { $0.name == "a\"b" })
		let columns = try await session.columns(of: table)
		XCTAssertEqual(columns.map(\.name), ["id", "name", "data", "price"])
		XCTAssertTrue(columns[0].primaryKey)
		XCTAssertTrue(columns[1].notNull)
		XCTAssertEqual(columns[1].type, "character varying(20)")

		let read = try await session.run(session.selectAll(from: table), limit: 2)
		XCTAssertEqual(read.rows, [[.integer(1), .text("žluť"), .blob(2), .text("1.50")], [.integer(2), .text("y"), .null, .null]])
		XCTAssertTrue(read.truncated)
		XCTAssertFalse(read.wrote)

		await expectError(session, "SELECT * FROM missing")
		await expectError(session, "COPY \"a\"\"b\" FROM STDIN")
		await expectError(session, "COPY \"a\"\"b\" TO STDOUT")
		let open = try await session.run("BEGIN; SELECT repeat('x', 17000000) AS big", limit: 1)
		XCTAssertTrue(open.inTransaction)
		XCTAssertEqual(open.rows.count, 1)
		await expectError(session, "SELECT 1/0")
		let closed = try await session.run("ROLLBACK", limit: 1)
		XCTAssertFalse(closed.inTransaction)
	}

	func testReadsTheDiagram() async throws {
		let session = try await PostgresSession.open(options(), writable: true)
		defer { session.close() }
		try await TableDiagramTests.check(session)
		try await SchemaComparisonTests.check(session, .postgresql)
		try await PHPDatabaseRowsTests.check(session, .postgresql, moment: "TIMESTAMP WITH TIME ZONE")
	}

	func testCancelStopsTheStatementOnly() async throws {
		for writable in [true, false] {
			let session = try await PostgresSession.open(options(), writable: writable)
			defer { session.close() }
			let started = ContinuousClock.now
			let task = Task { try await session.run("SELECT pg_sleep(30)", limit: 1) }
			try await Task.sleep(for: .milliseconds(500))
			session.cancel()
			do {
				_ = try await task.value
				XCTFail("Not stopped")
			} catch is CancellationError {}
			XCTAssertLessThan(ContinuousClock.now - started, .seconds(4))
			let next = try await session.run("SELECT 1", limit: 1)
			XCTAssertEqual(next.rows, [[.integer(1)]])
		}
	}

	func testReadOnlySessionCannotWrite() async throws {
		let writer = try await PostgresSession.open(options(), writable: true)
		defer { writer.close() }
		_ = try await writer.run("DROP TABLE IF EXISTS ro; CREATE TABLE ro (a int)", limit: 1)
		let session = try await PostgresSession.open(options(), writable: false)
		defer { session.close() }
		for sql in [
			"INSERT INTO ro VALUES (1)", "CREATE TABLE ro2 (a int)", "DROP TABLE ro", "TRUNCATE ro",
			"DO $$ BEGIN SET transaction_read_only = off; INSERT INTO ro VALUES (1); END $$",
			"DO $$ BEGIN COMMIT; SET SESSION CHARACTERISTICS AS TRANSACTION READ WRITE; COMMIT; INSERT INTO ro VALUES (1); END $$",
			"DO $$ BEGIN ROLLBACK; INSERT INTO ro VALUES (1); END $$",
			"SELECT set_config('transaction_read_only', 'off', true); INSERT INTO ro VALUES (1)",
		] {
			await expectError(session, sql)
		}
		// Each of these may succeed or fail alone. The write after it must not.
		for sql in [
			"SET SESSION CHARACTERISTICS AS TRANSACTION READ WRITE", "SET default_transaction_read_only = off",
			"BEGIN READ WRITE", "COMMIT AND CHAIN", "ROLLBACK", "SET TRANSACTION READ WRITE", "RESET transaction_read_only",
		] {
			_ = try? await session.run(sql, limit: 1)
			await expectError(session, "INSERT INTO ro VALUES (1)")
		}
		let kept = try await session.run("SET application_name = 'kept'; SHOW application_name", limit: 1)
		XCTAssertEqual(kept.rows, [[.text("kept")]])
		XCTAssertFalse(kept.inTransaction)
		XCTAssertFalse(kept.wrote)
		let tables = try await session.tables()
		XCTAssertTrue(tables.contains { $0.name == "ro" })
		let count = try await writer.run("SELECT count(*) FROM ro", limit: 1)
		XCTAssertEqual(count.rows, [[.integer(0)]])
	}

	func testRefusesAWrongPassword() async throws {
		var options = try options()
		options.password += "x"
		do {
			try await PostgresSession.open(options, writable: true).close()
			XCTFail("A wrong password was accepted")
		} catch let error as DatabaseError {
			print("refused:", error.message)
		}
	}

	/// `localhost.` reaches this Mac but counts as any other host: the test server has no
	/// certificate the system trusts.
	func testRefusesAnUnverifiedServerElsewhere() async throws {
		var options = try options()
		options.host = "localhost."
		do {
			try await PostgresSession.open(options, writable: true).close()
			XCTFail("An unverified server was accepted")
		} catch let error as DatabaseError {
			print("refused:", error.message)
		}
	}

	func testVerifiesTheCertificate() async throws {
		var options = try options()
		guard let ca = ProcessInfo.processInfo.environment["MINORIDE_POSTGRES_CA"], !ca.isEmpty else {
			throw XCTSkip("No certificates configured")
		}
		options.caFile = ca + "/ca.pem"
		for host in ["localhost", "127.0.0.1"] {
			options.host = host
			let session = try await PostgresSession.open(options, writable: true)
			let encrypted = try await session.run("SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()", limit: 1)
			XCTAssertEqual(encrypted.rows, [[.text("t")]])
			XCTAssertTrue(session.isEncrypted)
			session.close()
		}
		options.caFile = ca + "/other.pem"
		do {
			try await PostgresSession.open(options, writable: true).close()
			XCTFail("An unknown authority was accepted")
		} catch is DatabaseError {}
	}
}
