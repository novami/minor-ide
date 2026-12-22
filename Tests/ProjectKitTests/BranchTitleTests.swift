import AppKit
import XCTest
@testable import MinorIDE

@MainActor
final class BranchTitleTests: XCTestCase {
	func testNameFieldStaysOnOneLine() {
		let name = String(repeating: "long-branch-name-", count: 20)
		let field = GitPanel.branchNameField(name)
		XCTAssertEqual(field.stringValue, name)
		XCTAssertEqual(field.cell?.wraps, false)
		XCTAssertEqual(field.cell?.isScrollable, true)
	}

	func testLongNameLosesItsMiddle() {
		let font = NSFont.systemFont(ofSize: 13)
		XCTAssertEqual(DocumentWindow.shortened("main", to: 120, font: font), "main")
		let short = DocumentWindow.shortened("feature/ABC-1234-long-name-of-a-branch", to: 120, font: font)
		XCTAssertTrue(short.hasPrefix("feature") && short.contains("…") && short.hasSuffix("branch"), short)
		XCTAssertLessThanOrEqual((short as NSString).size(withAttributes: [.font: font]).width, 120)
	}
}
