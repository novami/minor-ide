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

	/// A spreadsheet runs such text as a formula. Numbers stay as they are.
	func testCSVDefusesFormulas() {
		let cells = ["=1+1", "@SUM(A1)", "-12.50", "-x"].map { [DatabaseValue.text($0)] }
		XCTAssertEqual(ResultExport.csv(QueryResult(columns: ["a"], rows: cells)), "a\r\n'=1+1\r\n'@SUM(A1)\r\n-12.50\r\n'-x\r\n")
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
