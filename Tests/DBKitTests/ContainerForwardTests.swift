import XCTest
@testable import MinorIDE

final class ContainerForwardTests: XCTestCase {
	/// A stand-in for `docker` that only keeps what `exec` runs.
	private func docker(_ body: String) throws -> String {
		let file = FileManager.default.temporaryDirectory.appendingPathComponent("docker-" + UUID().uuidString)
		try Data(("#!/bin/sh\n" + body).utf8).write(to: file)
		try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
		addTeardownBlock { try? FileManager.default.removeItem(at: file) }
		return file.path
	}

	private let environment = ["PATH": "/usr/bin:/bin"]

	func testPassesBothWaysAndCleansUp() async throws {
		// exec -i <container> sh -c <script> bridge <host> <port>, answered as Redis would.
		let tool = try docker("""
		[ "$1 $2 $3 $4 $7 $8 $9" = "exec -i web-1 sh bridge localhost 6379" ] || { echo "$*" >&2; exit 9; }
		read -r a; read -r b; read -r c; read -r d; read -r e
		printf '+OK\\r\\n'
		cat >/dev/null
		""")
		let forward = try ContainerForward(container: "web-1", host: "localhost", port: 6379, docker: tool, environment: environment)
		var options = ServerOptions(host: "localhost", port: 6379, user: "")
		options.socket = forward.socketPath
		let session = try await RedisSession.open(options, writable: false)
		XCTAssertTrue(session.isOpen)
		XCTAssertNil(forward.failure)
		session.close()
		forward.close()
		XCTAssertFalse(forward.isRunning)
		XCTAssertFalse(FileManager.default.fileExists(atPath: (forward.socketPath as NSString).deletingLastPathComponent))
	}

	func testSaysWhyItFailed() async throws {
		let forward = try ContainerForward(container: "gone", host: "localhost", port: 6379, docker: docker("echo 'No such container: gone' >&2; exit 1"), environment: environment)
		var options = ServerOptions(host: "localhost", port: 6379, user: "")
		options.socket = forward.socketPath
		do {
			_ = try await RedisSession.open(options, writable: false)
			XCTFail("connected")
		} catch {}
		try await Task.sleep(for: .milliseconds(100))
		XCTAssertEqual(forward.failure, Strings.database.containerFailed(reason: "No such container: gone"))
	}

	func testRefusesWhatIsNoName() {
		for (container, host) in [("-v", "localhost"), ("a b", "localhost"), ("", "localhost"), ("a", "-e"), ("a", "x;y"), ("a", "")] {
			XCTAssertThrowsError(try ContainerForward(container: container, host: host, port: 1, docker: "/usr/bin/true", environment: [:]), container + host)
		}
		XCTAssertFalse(DatabaseConnection(name: "x", container: "").isComplete)
		XCTAssertTrue(DatabaseConnection(name: "x", container: "app-redis-1").isComplete)
		XCTAssertEqual(DatabaseConnection(name: "x", user: "root", container: "app-db-1").summary, "root@app-db-1")
	}

	/// Containers without published ports: `TEST_RUNNER_MINORIDE_CONTAINERS=<docker>|<redis>|<mysql>|<root password>`. Skipped without it.
	func testRealContainers() async throws {
		guard let parts = ProcessInfo.processInfo.environment["MINORIDE_CONTAINERS"]?.components(separatedBy: "|"), parts.count == 4 else { throw XCTSkip("no containers") }
		let environment = ProcessInfo.processInfo.environment
		func options(_ container: String, _ port: Int, user: String = "", password: String = "") throws -> (ServerOptions, ContainerForward) {
			let forward = try ContainerForward(container: container, host: "localhost", port: port, docker: parts[0], environment: environment)
			return (ServerOptions(host: "localhost", port: port, user: user, password: password, socket: forward.socketPath), forward)
		}
		let (redis, one) = try options(parts[1], 6379)
		let session = try await RedisSession.open(redis, writable: true)
		// Longer than any buffer on the way, there and back.
		let long = String(repeating: "0123456789", count: 300_000)
		_ = try await session.run("SET long \(long)", limit: 1)
		let length = try await session.run("STRLEN long", limit: 1)
		XCTAssertEqual(length.rows, [[.integer(3_000_000)]])
		let back = try await session.run("GET long\nPING", limit: 1)
		XCTAssertEqual(back.rows, [[.text("PONG")]])
		session.close()
		one.close()

		let (mysql, two) = try options(parts[2], 3306, user: "root", password: parts[3])
		let database = try await MySQLSession.open(mysql, writable: false)
		let version = try await database.run("SELECT 1 + 1 AS two", limit: 1)
		XCTAssertEqual(version.rows, [[.integer(2)]])
		// Stopping needs a second connection.
		let started = Date()
		Task {
			try await Task.sleep(for: .milliseconds(300))
			database.cancel()
		}
		do {
			_ = try await database.run("SELECT SLEEP(20)", limit: 1)
			XCTFail("not stopped")
		} catch { XCTAssertTrue(error is CancellationError, "\(error)") }
		XCTAssertLessThan(Date().timeIntervalSince(started), 5)
		database.close()
		two.close()
	}

	/// `TEST_RUNNER_MINORIDE_CONTAINER_POSTGRES=<docker>|<container>|<password of postgres>`. Skipped without it.
	func testRealPostgres() async throws {
		let environment = ProcessInfo.processInfo.environment
		guard let parts = environment["MINORIDE_CONTAINER_POSTGRES"]?.components(separatedBy: "|"), parts.count == 3 else { throw XCTSkip("no container") }
		let forward = try ContainerForward(container: parts[1], host: "localhost", port: 5432, docker: parts[0], environment: environment)
		defer { forward.close() }
		let options = ServerOptions(host: "localhost", port: 5432, user: "postgres", password: parts[2], database: "postgres", socket: forward.socketPath)
		let session = try await PostgresSession.open(options, writable: false)
		// Closing one connection must not touch the others, the server is the first process of its container.
		let short = try await PostgresSession.open(options, writable: false)
		short.close()
		try await Task.sleep(for: .seconds(1))
		let sum = try await session.run("SELECT 1 + 1 AS two, length(repeat('x', 3000000)) AS long", limit: 1)
		XCTAssertEqual(sum.rows, [[.integer(2), .integer(3_000_000)]])
		// Stopping needs a second connection.
		let started = Date()
		Task {
			try await Task.sleep(for: .milliseconds(300))
			session.cancel()
		}
		do {
			_ = try await session.run("SELECT pg_sleep(20)", limit: 1)
			XCTFail("not stopped")
		} catch { XCTAssertTrue(error is CancellationError, "\(error)") }
		XCTAssertLessThan(Date().timeIntervalSince(started), 5)
		session.close()
	}
}
