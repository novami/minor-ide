import AppKit
import XCTest
@testable import MinorIDE

@MainActor
final class BranchTitleTests: XCTestCase {
	func testNameFieldStaysOnOneLine() {
		// AppKit wraps in a field made this way.
		let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
		XCTAssertEqual(field.cell?.wraps, true)
		field.keepOnOneLine()
		XCTAssertEqual(field.cell?.wraps, false)
		XCTAssertEqual(field.cell?.isScrollable, true)
		XCTAssertTrue(field.usesSingleLineMode)
		field.keepOnOneLine(keepingLineBreaks: true)
		XCTAssertFalse(field.usesSingleLineMode)
		XCTAssertEqual(field.cell?.wraps, false)
	}

	func testLongNameLosesItsMiddle() {
		let font = NSFont.systemFont(ofSize: 13)
		XCTAssertEqual(WorkspaceWindow.shortened("main", to: 120, font: font), "main")
		let short = WorkspaceWindow.shortened("feature/ABC-1234-long-name-of-a-branch", to: 120, font: font)
		XCTAssertTrue(short.hasPrefix("feature") && short.contains("…") && short.hasSuffix("branch"), short)
		XCTAssertLessThanOrEqual((short as NSString).size(withAttributes: [.font: font]).width, 120)
	}
}
