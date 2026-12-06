import XCTest
@testable import MinorIDE

final class SQLCompletionTests: XCTestCase {
	private let tables = [SchemaTable(name: "users"), SchemaTable(name: "orders"), SchemaTable(name: "order items")]
	private func column(_ name: String, _ type: String = "int") -> SchemaColumn {
		SchemaColumn(name: name, type: type, notNull: false, primaryKey: false)
	}

	/// `|` marks the caret.
	private func labels(_ text: String, dialect: SQLStatements.Dialect = .sqlite) async -> [String]? {
		let caret = text.utf8.firstIndex(of: UInt8(ascii: "|")).map { text.utf8.distance(from: text.utf8.startIndex, to: $0) }!
		guard let analysis = SQLCompletion.analyze(text.replacingOccurrences(of: "|", with: ""), caret: caret, dialect: dialect) else { return nil }
		let found = await SQLCompletion.proposals(for: analysis, tables: tables, dialect: dialect) { table in
			table.name == "users" ? [column("id"), column("full name", "text")] : [column("id"), column("user_id")]
		}
		return found.map(\.insertText)
	}

	func testTablesAfterFromAndJoin() async {
		let afterFrom = await labels("SELECT * FROM |")
		XCTAssertEqual(afterFrom, ["users", "orders", "\"order items\""])
		let afterJoin = await labels("select 1 from users u join or|")
		XCTAssertEqual(afterJoin, ["users", "orders", "\"order items\""])
		let list = await labels("select 1 from users u, |")
		XCTAssertEqual(list?.first, "users")
	}

	func testColumnsAfterAliasEvenBeforeFrom() async {
		let alias = await labels("SELECT u.| FROM users AS u JOIN orders o ON o.user_id = u.id")
		XCTAssertEqual(alias, ["id", "\"full name\""])
		let other = await labels("SELECT x FROM users u JOIN orders o ON o.|")
		XCTAssertEqual(other, ["id", "user_id"])
		let byName = await labels("SELECT orders.| FROM orders")
		XCTAssertEqual(byName, ["id", "user_id"])
	}

	func testColumnsOfTheStatementThenTablesAndKeywords() async throws {
		let found = await labels("SELECT | FROM users; SELECT * FROM orders")
		let all = try XCTUnwrap(found)
		XCTAssertEqual(Array(all.prefix(3)), ["id", "\"full name\"", "users"])
		XCTAssertTrue(all.contains("SELECT"))
		XCTAssertFalse(all.contains("user_id"))
	}

	func testNothingInStringsAndComments() async {
		let string = await labels("SELECT 'abc|' FROM users")
		XCTAssertNil(string)
		let comment = await labels("SELECT 1 -- note |")
		XCTAssertNil(comment)
		let block = await labels("SELECT /* x | */ 1")
		XCTAssertNil(block)
		let after = await labels("SELECT 'a' |")
		XCTAssertNotNil(after)
	}

	func testQuotingPerDialect() {
		XCTAssertEqual(SQLCompletion.quote("full name", .mysql), "`full name`")
		XCTAssertEqual(SQLCompletion.quote("order", .postgresql), "\"order\"")
		XCTAssertEqual(SQLCompletion.quote("1a", .sqlite), "\"1a\"")
		XCTAssertEqual(SQLCompletion.quote("name", .sqlite), "name")
	}
}
