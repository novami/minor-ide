import AppKit
import XCTest
import SwiftTerm
@testable import MinorIDE

@MainActor
final class TerminalGuardTests: XCTestCase {
	func testOutputCannotUseClipboard() throws {
		let view = MinorIDE.TerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
		let delegate = try XCTUnwrap(view.terminalDelegate)
		XCTAssertFalse(delegate === view)
		// "minoride-osc52". Other tests use the pasteboard at the same time.
		view.feed(text: "\u{1B}]52;c;bWlub3JpZGUtb3NjNTI=\u{07}")
		XCTAssertNotEqual(NSPasteboard.general.string(forType: .string), "minoride-osc52")
		XCTAssertNil(delegate.clipboardRead(source: view))
		XCTAssertTrue(delegate.kittyClipboardCapabilities(source: view).isEmpty)
		XCTAssertNil(delegate.kittyClipboardRead(source: view, location: .standard, mimeType: "text/plain"))
	}

	/// A real process: its output reaches the view's host, but not the pasteboard.
	func testProcessOutputReachesTheHostButNotTheClipboard() {
		let view = MinorIDE.TerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
		let host = Host()
		host.titled = expectation(description: "title")
		host.ended = expectation(description: "exit")
		view.processDelegate = host
		view.startProcess(executable: "/bin/sh",
		                  args: ["-c", #"printf '\033]52;c;bWlub3JpZGUtb3NjNTI=\007\033]0;done\007'; sleep 1"#])
		waitForExpectations(timeout: 10)
		XCTAssertNotEqual(NSPasteboard.general.string(forType: .string), "minoride-osc52")
	}

	private final class Host: LocalProcessTerminalViewDelegate {
		var titled: XCTestExpectation?
		var ended: XCTestExpectation?

		nonisolated func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
		nonisolated func hostCurrentDirectoryUpdate(source: SwiftTerm.TerminalView, directory: String?) {}
		nonisolated func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
			MainActor.assumeIsolated {
				if title == "done" { titled?.fulfill() }
			}
		}
		nonisolated func processTerminated(source: SwiftTerm.TerminalView, exitCode: Int32?) {
			MainActor.assumeIsolated { ended?.fulfill() }
		}
	}

	func testOnlyWebAndMailLinksOpen() throws {
		for address in ["http://a.test", "HTTPS://a.test/x", "mailto:a@a.test"] {
			XCTAssertTrue(MinorIDE.TerminalView.opens(try XCTUnwrap(URL(string: address))))
		}
		for address in ["file:///Applications", "ssh://host", "x-custom:run", "relative/path"] {
			XCTAssertFalse(MinorIDE.TerminalView.opens(try XCTUnwrap(URL(string: address))))
		}
	}
}
