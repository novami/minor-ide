import XCTest
@testable import MinorIDE

final class ResultExportTests: XCTestCase {
	private let result = QueryResult(columns: ["id", "name"], rows: [
		[.integer(1), .text("a, \"b\"\nc")],
		[.integer(2), .null],
		[.real(1.5), .blob(3)],
	])

	func testCSV() {
		XCTAssertEqual(ResultExport.csv(result), "id,name\r\n1,\"a, \"\"b\"\"\nc\"\r\n2,\r\n1.5,\r\n")
	}

	func testJSON() throws {
		let text = ResultExport.json(result)
		let parsed = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]]
		XCTAssertEqual(parsed?.count, 3)
		XCTAssertEqual(parsed?[0]["name"] as? String, "a, \"b\"\nc")
		XCTAssertTrue(parsed?[1]["name"] is NSNull)
		XCTAssertEqual(parsed?[2]["id"] as? Double, 1.5)
		XCTAssertEqual(ResultExport.json(QueryResult()), "[]\n")
	}
}
