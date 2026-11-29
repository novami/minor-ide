import AppKit
import XCTest
@testable import MinorIDE

@MainActor
final class TerminalGuardTests: XCTestCase {
	func testOutputCannotUseClipboard() throws {
		let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
		let delegate = try XCTUnwrap(view.terminalDelegate)
		XCTAssertFalse(delegate === view)
		// "minoride-osc52"; other tests use the pasteboard at the same time.
		view.feed(text: "\u{1B}]52;c;bWlub3JpZGUtb3NjNTI=\u{07}")
		XCTAssertNotEqual(NSPasteboard.general.string(forType: .string), "minoride-osc52")
		XCTAssertNil(delegate.clipboardRead(source: view))
	}

	func testOnlyWebAndMailLinksOpen() throws {
		for address in ["http://a.test", "HTTPS://a.test/x", "mailto:a@a.test"] {
			XCTAssertTrue(TerminalView.opens(try XCTUnwrap(URL(string: address))))
		}
		for address in ["file:///Applications", "ssh://host", "x-custom:run", "relative/path"] {
			XCTAssertFalse(TerminalView.opens(try XCTUnwrap(URL(string: address))))
		}
	}
}
