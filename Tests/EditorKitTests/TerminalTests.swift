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

	/// A line feed written in three bytes is no text to copy.
	func testOverlongUTF8IsReplaced() {
		let s = TerminalScreen(cols: 10, rows: 4)
		var parser = TerminalParser()
		parser.feed([0x61, 0xE0, 0x80, 0x8A, 0x62], into: s)
		XCTAssertEqual(row(s, 0), "a\u{FFFD}b")
	}

	/// A program in the terminal gets no pipe or socket of the app.
	func testProgramInheritsNoDescriptors() throws {
		final class Box: @unchecked Sendable {
			let lock = NSLock()
			var bytes: [UInt8] = []
		}
		var pipes: [Int32] = [0, 0]
		XCTAssertEqual(pipe(&pipes), 0) // without close-on-exec
		defer { pipes.forEach { close($0) } }
		let box = Box()
		let ended = expectation(description: "exit")
		let command = "[ -e /dev/fd/\(pipes[0]) ] || [ -e /dev/fd/\(pipes[1]) ] && printf open || printf closed"
		let process = TerminalProcess(executable: "/bin/sh", arguments: ["sh", "-c", command], environment: ["TERM=xterm"],
		                              directory: "/", size: (80, 24),
		                              onOutput: { b in box.lock.withLock { box.bytes += b } }, onExit: { _ in ended.fulfill() })
		XCTAssertNotNil(process)
		wait(for: [ended], timeout: 10)
		XCTAssertEqual(String(decoding: box.lock.withLock { box.bytes }, as: UTF8.self), "closed")
	}

	/// A restart for an update asks when it would end such a program.
	func testKnowsTheProgramRunningInAShell() throws {
		let shell = try XCTUnwrap(TerminalProcess(executable: "/bin/sh", arguments: ["sh", "-i"], environment: ["TERM=xterm", "PATH=/usr/bin:/bin"],
		                                          directory: "/", size: (80, 24), onOutput: { _ in }, onExit: { _ in }))
		defer { shell.hangUp() }
		func wait(for program: String?) -> Bool {
			let end = Date().addingTimeInterval(10)
			while shell.foregroundProgram != program, Date() < end { usleep(20_000) }
			return shell.foregroundProgram == program
		}
		XCTAssertTrue(wait(for: nil))
		shell.send(Array("sleep 60\n".utf8))
		XCTAssertTrue(wait(for: "sleep"))
		shell.send([3]) // ⌃C
		XCTAssertTrue(wait(for: nil))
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

	/// A title keeps no control characters and no bidirectional override.
	func testTitleDropsOverrides() {
		let s = TerminalScreen(cols: 10, rows: 4)
		var title: String?
		s.onTitle = { title = $0 }
		var parser = TerminalParser()
		parser.feed(Array("\u{1B}]2;a\u{202E}b\u{85}c\u{07}".utf8), into: s)
		XCTAssertEqual(title, "abc")
	}

	/// Narrowing and widening again loses nothing, and the cursor stays after the text.
	func testResizeRewrapsLines() {
		let s = screen("0123456789ABCDEFGHIJ0123456789\r\nnext", cols: 20, rows: 5)
		func all() -> String { s.text(from: s.position(line: 0, col: 0), to: s.position(line: s.lineCount - 1, col: s.cols - 1)).trimmingCharacters(in: .newlines) }
		s.resize(cols: 7, rows: 5)
		XCTAssertEqual(all(), "0123456789ABCDEFGHIJ0123456789\nnext")
		s.resize(cols: 40, rows: 5)
		XCTAssertEqual(all(), "0123456789ABCDEFGHIJ0123456789\nnext")
		XCTAssertEqual(s.cursor.x, 4)
		XCTAssertEqual(row(s, s.cursor.y), "next")
	}

	func testFindIsSmartCaseAndFindsLinks() {
		let s = screen("Foo foo\r\nxfoo漢foo", cols: 20, rows: 4)
		XCTAssertEqual(s.find("foo").count, 4)
		XCTAssertEqual(s.find("Foo").count, 1)
		let last = s.find("foo")[3]
		XCTAssertEqual(last.from.col, 6)
		XCTAssertEqual(last.to.col, 8)
	}

	/// Random and real program output, with the size changing in between, must never crash.
	func testGarbageAndResizesDoNotCrash() {
		var seed: UInt64 = 42
		func next(_ n: Int) -> Int {
			seed = seed &* 6364136223846793005 &+ 1442695040888963407
			return Int(seed >> 33) % n
		}
		let pieces = ["\u{1B}", "[", "]", "?", ";", ":", "0", "1", "5", "99", "H", "J", "K", "m", "r", "L", "M", "P", "@", "X", "h", "l", "(", "0", "\r", "\n", "\t",
		              "\u{8}", "a", "漢", "e\u{301}", "😀", "\u{07}", "\u{1B}[?1049h", "\u{1B}[?1049l", "\u{1B}[3J", "\u{1B}[1;1r", "\u{1B}[38;2;1;2;3m", "\u{80}", "\u{1B}]0;t\u{07}"]
		let s = TerminalScreen(cols: 12, rows: 5)
		var parser = TerminalParser()
		for _ in 0..<4000 {
			var chunk = ""
			for _ in 0..<(1 + next(30)) { chunk += pieces[next(pieces.count)] }
			parser.feed(Array(chunk.utf8), into: s)
			if next(6) == 0 { s.resize(cols: 1 + next(30), rows: 1 + next(12)) }
			_ = s.text(from: s.position(line: 0, col: 0), to: s.position(line: s.lineCount - 1, col: s.cols - 1))
		}
		XCTAssertEqual(s.grid.count, s.rows)
		XCTAssertTrue(s.grid.allSatisfy { $0.cells.count == s.cols })
	}

	func testRealProgramsDoNotCrash() {
		final class Box: @unchecked Sendable {
			let lock = NSLock()
			var bytes: [UInt8] = []
		}
		for command in ["top -l 1 -n 5", "ls -laG /usr/bin | head -80", "vim -u NONE -c 'qa!' 2>/dev/null; exit 0", "less -F /etc/hosts"] {
			let box = Box()
			let ended = expectation(description: command)
			let process = TerminalProcess(executable: "/bin/sh", arguments: ["sh", "-c", command], environment: ["TERM=xterm-256color", "LANG=en_US.UTF-8", "PATH=/usr/bin:/bin"],
			                              directory: "/", size: (100, 30),
			                              onOutput: { b in box.lock.withLock { box.bytes += b } }, onExit: { _ in ended.fulfill() })
			XCTAssertNotNil(process)
			wait(for: [ended], timeout: 20)
			let s = TerminalScreen(cols: 100, rows: 30)
			var parser = TerminalParser()
			let bytes = box.lock.withLock { box.bytes }
			for (i, piece) in stride(from: 0, to: bytes.count, by: 97).enumerated() {
				parser.feed(Array(bytes[piece..<min(piece + 97, bytes.count)]), into: s)
				if i % 7 == 0 { s.resize(cols: 40 + i % 90, rows: 10 + i % 30) }
			}
			XCTAssertEqual(s.grid.count, s.rows, command)
		}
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

	/// Without clipping its background covered the panel header above the terminal.
	func testViewDoesNotDrawOutsideItself() {
		XCTAssertTrue(TerminalView(frame: NSRect(x: 0, y: 0, width: 200, height: 100)).clipsToBounds)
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
