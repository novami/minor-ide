import AppKit
import XCTest
@testable import MinorIDE

@MainActor
final class BranchTitleTests: XCTestCase {
	func testLongNameLosesItsMiddle() {
		let font = NSFont.systemFont(ofSize: 13)
		XCTAssertEqual(DocumentWindow.shortened("main", to: 120, font: font), "main")
		let short = DocumentWindow.shortened("feature/ABC-1234-long-name-of-a-branch", to: 120, font: font)
		XCTAssertTrue(short.hasPrefix("feature") && short.contains("…") && short.hasSuffix("branch"), short)
		XCTAssertLessThanOrEqual((short as NSString).size(withAttributes: [.font: font]).width, 120)
	}
}
