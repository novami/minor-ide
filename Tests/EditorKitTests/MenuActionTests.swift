import AppKit
import XCTest
@testable import MinorIDE

@MainActor
final class MenuActionTests: XCTestCase {
	/// What a click on the item does: its action, sent to its target with the item.
	func testChoosingTheItemRunsTheClosure() throws {
		var ran = false
		let item = MenuAction("x") { ran = true }
		let target = try XCTUnwrap(item.target as? NSObject)
		_ = target.perform(try XCTUnwrap(item.action), with: item)
		XCTAssertTrue(ran)
	}
}
