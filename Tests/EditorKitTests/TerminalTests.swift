import AppKit
import XCTest
@testable import MinorIDE

@MainActor
final class TerminalTests: XCTestCase {
	private func screen(_ input: String, cols: Int = 10, rows: Int = 4) -> TerminalScreen {
		let screen = TerminalScreen(cols: cols, rows: rows)
		var parser = TerminalParser()
		parser.feed(Array(input.utf8), into: screen)
		return screen
	}

	private func row(_ screen: TerminalScreen, _ y: Int) -> String {
		var text = String.UnicodeScalarView()
		for c in screen.grid[y].cells where c.scalar != 0 { text.append(TerminalScreen.scalar(c.scalar)) }
		var s = String(text)
		while s.last == " " { s.removeLast() }
		return s
	}

	func testTextWrapsAndScrolls() {
		let s = screen("0123456789abc\r\nx\r\n1\r\n2\r\n3")
		XCTAssertEqual(s.scrollbackCount, 2)
		XCTAssertEqual(s.text(from: s.position(line: 0, col: 0), to: s.position(line: s.lineCount - 1, col: 9)), "0123456789abc\nx\n1\n2\n3")
	}

	func testCursorEraseAndColors() {
		let s = screen("hello\u{1B}[1;3H\u{1B}[K\u{1B}[31;1mX\u{1B}[38;2;1;2;3mY\u{1B}[0m")
		XCTAssertEqual(row(s, 0), "heXY")
		XCTAssertEqual(s.grid[0].cells[2].fg, .indexed(1))
		XCTAssertTrue(s.grid[0].cells[2].flags.contains(.bold))
		XCTAssertEqual(s.grid[0].cells[3].fg.components?.b, 3)
		XCTAssertTrue(s.grid[0].cells[4].fg.isDefault)
	}

	func testWideAndCombiningCharacters() {
		let s = screen("a漢e\u{301}")
		XCTAssertEqual(s.cursor.x, 4)
		XCTAssertEqual(s.grid[0].cells[3].scalar, 0xE9)
	}

	func testAlternateScreenKeepsTheMainOne() {
		let s = screen("main\u{1B}[?1049h\u{1B}[2Jalt\u{1B}[?1049l")
		XCTAssertEqual(row(s, 0), "main")
		XCTAssertFalse(s.isAlternate)
	}

	/// Programs can set the title and ask questions, but not use the clipboard.
	func testTitleRepliesAndNoClipboard() {
		let s = TerminalScreen(cols: 10, rows: 4)
		var title: String?
		var reply: [UInt8] = []
		s.onTitle = { title = $0 }
		s.onReply = { reply += $0 }
		var parser = TerminalParser()
		parser.feed(Array("\u{1B}]52;c;bWlub3JpZGU=\u{07}\u{1B}]0;done\u{07}\u{1B}[3;4H\u{1B}[6n".utf8), into: s)
		XCTAssertEqual(title, "done")
		XCTAssertEqual(String(decoding: reply, as: UTF8.self), "\u{1B}[3;4R")
		XCTAssertNotEqual(NSPasteboard.general.string(forType: .string), "minoride")
		XCTAssertEqual(row(s, 0), "")
	}

	func testProcessOutputAndExit() {
		final class Box: @unchecked Sendable {
			let lock = NSLock()
			var bytes: [UInt8] = []
		}
		let box = Box()
		let ended = expectation(description: "exit")
		nonisolated(unsafe) var status: Int32?
		let process = TerminalProcess(executable: "/bin/sh", arguments: ["sh", "-c", "printf hi; exit 3"], environment: ["TERM=xterm"],
		                              directory: "/", size: (80, 24),
		                              onOutput: { b in box.lock.withLock { box.bytes += b } },
		                              onExit: { code in status = code; ended.fulfill() })
		XCTAssertNotNil(process)
		waitForExpectations(timeout: 10)
		XCTAssertEqual(status, 3)
		XCTAssertEqual(String(decoding: box.lock.withLock { box.bytes }, as: UTF8.self), "hi")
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
