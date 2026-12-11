import XCTest
@testable import MinorIDE

final class SQLHistoryTests: XCTestCase {
	func testKeepsNewestFirstWithoutRepeatsAndWithinTheLimit() throws {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hist-" + UUID().uuidString)
		defer { try? FileManager.default.removeItem(at: folder) }
		let history = SQLHistory(project: URL(fileURLWithPath: "/tmp/project"), in: folder)
		XCTAssertEqual(history.load(), [])
		history.add("select 1", connection: "a")
		history.add("  ", connection: "a")
		history.add("select 2\n", connection: "a")
		history.add("select 1", connection: "a")
		history.add("select 1", connection: "b")
		XCTAssertEqual(history.load().map(\.sql), ["select 1", "select 1", "select 2"])
		XCTAssertEqual(history.load().map(\.connection), ["b", "a", "a"])
		for number in 0..<(SQLHistory.limit + 5) { history.add("select \(number + 10)", connection: "a") }
		XCTAssertEqual(history.load().count, SQLHistory.limit)
		history.add(String(repeating: "x", count: SQLHistory.maxLength + 1), connection: "a")
		XCTAssertEqual(history.load().count, SQLHistory.limit)
		// Another project has its own file.
		XCTAssertEqual(SQLHistory(project: URL(fileURLWithPath: "/tmp/other"), in: folder).load(), [])
		history.clear()
		XCTAssertEqual(history.load(), [])
	}

	func testSkipsStatementsThatMaySetAPassword() {
		XCTAssertTrue(SQLHistory.mayHoldSecret("CREATE USER app IDENTIFIED BY 'x'"))
		XCTAssertTrue(SQLHistory.mayHoldSecret("alter role app password 'x'"))
		XCTAssertFalse(SQLHistory.mayHoldSecret("select password_hash from users"))
	}
}
