import Network
import XCTest
@testable import MinorIDE

final class RedisCommandTests: XCTestCase {
	private func words(_ line: String) -> [String]? { RedisCommand.arguments(line.utf8)?.map { String(decoding: $0, as: UTF8.self) } }

	func testArguments() {
		XCTAssertEqual(words(#"  SET "a b" 'it\'s' plain\n "" "#), ["SET", "a b", "it's", #"plain\n"#, ""])
		XCTAssertEqual(RedisCommand.arguments(#""\x00\xff\n\"\\""#.utf8), [[0, 0xFF, 0x0A, 0x22, 0x5C]])
		for bad in [#"GET "a"#, "GET 'a", #"GET "a"b"#] { XCTAssertNil(words(bad), bad) }
		for key: [UInt8] in [Array("plain:1".utf8), Array("a b".utf8), Array("čau \"x\"\\".utf8), [0xAC, 0xED, 0, 0x27], [], Array("#x".utf8), [0x0A]] {
			XCTAssertEqual(RedisCommand.arguments(RedisCommand.quoted(key).utf8), [key])
		}
		XCTAssertEqual(RedisCommand.quoted(Array("user:1".utf8)), "user:1")
	}

	func testCommandsOfATextAreItsLines() {
		let text = "# note\nGET a; b\r\n\n  SET x 1  \n"
		XCTAssertEqual(SQLStatements.ranges(in: text, dialect: .redis).map { String(decoding: Array(text.utf8)[$0], as: UTF8.self) }, ["GET a; b", "SET x 1"])
		XCTAssertEqual(SQLStatements.statement(in: text, at: 10, dialect: .redis), "GET a; b")
	}

	func testOnlyKnownReadingCommandsPassWithoutWrites() {
		func reads(_ line: String) -> Bool { RedisCommand.isReadOnly(RedisCommand.arguments(line.utf8) ?? []) }
		for line in ["get a", "HGETALL h", "CONFIG GET *", "memory usage k", "SCAN 0", "INFO"] { XCTAssertTrue(reads(line), line) }
		for line in ["SET a 1", "CONFIG SET x 1", "CONFIG", "SORT l STORE m", "GETEX a", "GETDEL a", "GEORADIUS k 1 1 1 m STORE x", "EVAL x 0", "FLUSHALL",
		             "SHUTDOWN", "DEBUG SLEEP 1", "CLIENT KILL ID 1", "SCRIPT FLUSH", "UNKNOWN", ""] { XCTAssertFalse(reads(line), line) }
		XCTAssertTrue(RedisCommand.isUnsupported([Array("Monitor".utf8)]))
		XCTAssertTrue(RedisCommand.reading.isDisjoint(with: RedisCommand.writing))
		for line in ["AUTH x", "config set requirepass y", "ACL SETUSER a >b", "HELLO 3 AUTH a b"] { XCTAssertTrue(RedisCommand.mayHoldSecret(line), line) }
		XCTAssertFalse(RedisCommand.mayHoldSecret("GET author:1"))
	}

	func testKeysInFolders() {
		let tree = RedisKeyFolder.tree(["session:2", "session:10", "alone:x", "plain", "q:mail:a", "q:mail:b", "q:c", ":", "::", "a:b:c:1", "a:b:c:2"].map { SchemaTable(name: $0) })
		XCTAssertEqual(tree.folders.map(\.path), [":", "a:b:c:", "q:", "session:"])
		XCTAssertEqual(tree.folders[1].name, "a:b:c")
		XCTAssertEqual(tree.keys.map(\.name), ["alone:x", "plain"])
		XCTAssertEqual(tree.folders[2].folders.map(\.path), ["q:mail:"])
		XCTAssertEqual(tree.folders[2].count, 3)
		XCTAssertEqual(tree.folders[3].keys.map(\.name), ["session:2", "session:10"])
		XCTAssertEqual(tree.count, 11)
	}

	func testRepliesAsTables() {
		func bulk(_ text: String) -> RedisReply { .bulk(Array(text.utf8)) }
		func table(_ reply: RedisReply, _ command: String, limit: Int = 10) -> QueryResult { reply.table(for: RedisCommand.arguments(command.utf8) ?? [], limit: limit) }
		XCTAssertEqual(table(.bulk(nil), "GET a").rows, [[.null]])
		XCTAssertEqual(table(.bulk([0xFF, 0]), "GET a").rows, [[.blob(2)]])
		let hash = table(.array([bulk("7"), .array([bulk("a"), bulk("1"), bulk("b"), bulk("2")])]), "HSCAN h 0", limit: 1)
		XCTAssertEqual(hash.columns, ["field", "value"])
		XCTAssertEqual(hash.rows, [[.text("a"), .text("1")]])
		XCTAssertTrue(hash.truncated)
		let stream = table(.array([.array([bulk("1-0"), .array([bulk("x"), bulk("1")])]), .array([bulk("2-0"), .array([bulk("y"), bulk("2")])])]), "XRANGE s - +")
		XCTAssertEqual(stream.columns, ["id", "x", "y"])
		XCTAssertEqual(stream.rows, [[.text("1-0"), .text("1"), .null], [.text("2-0"), .null, .text("2")]])
		XCTAssertEqual(table(.array([.integer(1), .array([bulk("a b"), .bulk(nil)])]), "X").rows, [[.integer(1), .integer(1)], [.integer(2), .text("[\"a b\", nil]")]])
		XCTAssertEqual(table(bulk("# Server\r\nport:1\r\n"), "INFO").rows, [[.text("# Server"), .null], [.text("port"), .text("1")]])
		XCTAssertEqual(RedisReply.encoded([Array("GET".utf8), Array("č".utf8)]), Array("*2\r\n$3\r\nGET\r\n$2\r\nč\r\n".utf8))
	}

	func testProposals() {
		let keys = [SchemaTable(name: "a b", detail: "hash", reference: "\"a b\"")]
		let first = RedisCommand.proposals(in: "GET x\nHG", caret: 8, keys: keys)
		XCTAssertEqual(first?.start, 6)
		XCTAssertTrue(first?.words.contains { $0.label == "HGETALL" } == true)
		let second = RedisCommand.proposals(in: "GET a", caret: 5, keys: keys)
		XCTAssertEqual(second?.start, 4)
		XCTAssertEqual(second?.words.map(\.insert), ["\"a b\""])
		XCTAssertNil(RedisCommand.proposals(in: "# GET a", caret: 7, keys: keys))
	}

	func testDatabaseIsANumber() {
		XCTAssertTrue(DatabaseConnection(name: "r", kind: .redis).isComplete)
		XCTAssertTrue(DatabaseConnection(name: "r", kind: .redis, database: "3").isComplete)
		XCTAssertFalse(DatabaseConnection(name: "r", kind: .redis, database: "app").isComplete)
		XCTAssertEqual(DatabaseConnection(kind: .redis).effectivePort, 6379)
	}
}

/// Against a real server, empty in the given database: `TEST_RUNNER_MINORIDE_REDIS=port|user|password|database`, over TLS with
/// `TEST_RUNNER_MINORIDE_REDIS_CA`, the file of its authority. Skipped without it.
final class RedisSessionTests: XCTestCase {
	private func options() throws -> ServerOptions {
		guard let text = ProcessInfo.processInfo.environment["MINORIDE_REDIS"] else { throw XCTSkip("no Redis") }
		let parts = text.components(separatedBy: "|")
		return ServerOptions(host: "127.0.0.1", port: try XCTUnwrap(Int(parts[0])), user: parts[1], password: parts[2], database: parts[3],
		                     caFile: ProcessInfo.processInfo.environment["MINORIDE_REDIS_CA"])
	}

	func testKeysValuesAndErrors() async throws {
		let session = try await RedisSession.open(options(), writable: true)
		defer { session.close() }
		let filled = try await session.run("""
		SET session:1 "{\\"a\\":1}" EX 3600
		SET "\\xac\\xed" bin
		HSET "user 1" name Eva age 30
		RPUSH list a b c
		SADD tags x
		ZADD board 1.5 eva
		XADD log 1-1 level info
		""", limit: 10)
		XCTAssertTrue(filled.wrote)
		let keys = try await session.tables()
		XCTAssertEqual(keys.map(\.name).sorted(), ["\"\\xac\\xed\"", "board", "list", "log", "session:1", "tags", "user 1"])
		XCTAssertFalse(session.hasMoreKeys)
		func rows(_ name: String) async throws -> [[DatabaseValue]] {
			try await session.run(session.selectAll(from: XCTUnwrap(keys.first { $0.name == name })), limit: 100).rows
		}
		let values = try await [rows("session:1"), rows("\"\\xac\\xed\""), rows("user 1"), rows("tags"), rows("board"), rows("log")]
		XCTAssertEqual(values, [[[.text("{\"a\":1}")]], [[.text("bin")]], [[.text("name"), .text("Eva")], [.text("age"), .text("30")]],
		                        [[.integer(1), .text("x")]], [[.text("eva"), .text("1.5")]], [[.text("1-1"), .text("info")]]])
		let list = try await session.run("LRANGE list 0 -1", limit: 2)
		XCTAssertEqual(list.rows.count, 2)
		XCTAssertTrue(list.truncated)
		XCTAssertFalse(list.wrote)
		let facts = try await session.columns(of: XCTUnwrap(keys.first { $0.name == "session:1" }))
		XCTAssertEqual(facts.count, 4)

		// An error leaves the connection usable, and nothing runs before a line that cannot.
		do {
			_ = try await session.run("INCR list", limit: 1)
			XCTFail("no error")
		} catch { XCTAssertTrue(error.localizedDescription.hasPrefix("WRONGTYPE"), error.localizedDescription) }
		do {
			_ = try await session.run("DEL list\nMONITOR", limit: 1)
			XCTFail("no error")
		} catch {}
		let exists = try await session.run("EXISTS list", limit: 1)
		XCTAssertEqual(exists.rows, [[.integer(1)]])

		// Another database is left again.
		_ = try await session.run("SELECT 9\nDBSIZE", limit: 1)
		let again = try await session.run("DBSIZE", limit: 1)
		XCTAssertEqual(again.rows, [[.integer(7)]])
		// Also when a transaction of two runs chose it.
		_ = try await session.run("MULTI\nSELECT 9", limit: 1)
		_ = try await session.run("EXEC", limit: 1)
		let own = try await session.run("DBSIZE", limit: 1)
		XCTAssertEqual(own.rows, [[.integer(7)]])
		let open = try await session.run("MULTI\nINCR n", limit: 1)
		XCTAssertTrue(open.inTransaction)
		let closed = try await session.run("EXEC", limit: 1)
		XCTAssertFalse(closed.inTransaction)
	}

	func testReadOnlyAndStop() async throws {
		let options = try options(), session = try await RedisSession.open(options, writable: false)
		do {
			_ = try await session.run("SET x 1", limit: 1)
			XCTFail("written")
		} catch { XCTAssertEqual(error.localizedDescription, Strings.database.redisReadOnly(command: "SET")) }
		let ping = try await session.run("PING", limit: 1)
		XCTAssertEqual(ping.rows, [[.text("PONG")]])
		// A blocking command ends with the connection.
		let writer = try await RedisSession.open(options, writable: true)
		let started = Date()
		Task {
			try await Task.sleep(for: .milliseconds(300))
			writer.cancel()
		}
		do {
			_ = try await writer.run("BLPOP nothing 0", limit: 1)
			XCTFail("not stopped")
		} catch { XCTAssertTrue(error is CancellationError, "\(error)") }
		XCTAssertLessThan(Date().timeIntervalSince(started), 5)
		XCTAssertFalse(writer.isOpen)
		var wrong = options
		wrong.password = ""
		do {
			_ = try await RedisSession.open(wrong, writable: false)
			XCTFail("let in")
		} catch { XCTAssertEqual(error.localizedDescription, Strings.database.passwordRequired) }
	}

	/// 12,000 keys: the list ends at its limit, and quickly.
	func testManyKeys() async throws {
		let session = try await RedisSession.open(options(), writable: true)
		defer { session.close() }
		_ = try await session.run("EVAL \"for i = 1, 12000 do redis.call('SET', 'many:' .. i, i) end\" 0", limit: 1)
		let started = Date()
		let keys = try await session.tables()
		XCTAssertEqual(keys.count, RedisSession.maxKeys)
		XCTAssertTrue(session.hasMoreKeys)
		XCTAssertLessThan(Date().timeIntervalSince(started), 5)
		_ = try await session.run("FLUSHDB", limit: 1)
	}
}
