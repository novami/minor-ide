import XCTest
@testable import MinorIDE

@MainActor
final class GoToLineTests: XCTestCase {
	func testLineAndColumnStayInsideTheText() {
		let rope = Rope("one\nžluť two\nthree")
		XCTAssertEqual(DocumentWindow.offset(of: "2", in: rope), 4)
		XCTAssertEqual(DocumentWindow.offset(of: "2:2", in: rope), 6) // after the two bytes of ž
		XCTAssertEqual(DocumentWindow.offset(of: "1:99", in: rope), 3)
		XCTAssertEqual(DocumentWindow.offset(of: "99", in: rope), rope.offset(ofLine: 2))
		XCTAssertNil(DocumentWindow.offset(of: "x", in: rope))
	}
}
