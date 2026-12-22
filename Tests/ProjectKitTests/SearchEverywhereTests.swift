import XCTest
@testable import MinorIDE

@MainActor
final class SearchEverywhereTests: XCTestCase {
	private func row(_ title: String, _ query: String) -> QuickOpenPanel.Row {
		let score = FuzzyQuery(query).score(FuzzyPath(title)) ?? 0
		return QuickOpenPanel.Row(title: title, detail: "", icon: .symbol("x"), matched: query, score: score) { _ in }
	}

	func testBestMatchComesFirstWhicheverSourceItIsFrom() {
		let q = "blame"
		let files = [row("src/Features/Editor/GitBlameWindow.swift", q)]
		let symbols = [row("BlameColumn", q), row("blameLine", q)]
		let actions = [row("Blame", q)]
		let titles = QuickOpenPanel.blend([files, symbols, actions], query: q).map(\.title)
		XCTAssertEqual(titles.first, "Blame")
		XCTAssertEqual(Set(titles), ["Blame", "BlameColumn", "blameLine", "src/Features/Editor/GitBlameWindow.swift"])
		XCTAssertEqual(titles.last, "src/Features/Editor/GitBlameWindow.swift")
	}

	func testPanelStaysOnTheScreen() {
		let screen = NSRect(x: 0, y: 0, width: 1400, height: 900), window = NSRect(x: 100, y: 100, width: 1000, height: 700)
		func place(_ x: CGFloat, _ y: CGFloat) -> NSRect {
			QuickOpenPanel.place(NSSize(width: 600, height: 100), over: window, offset: NSPoint(x: x, y: y), tallest: 400, screen: screen)
		}
		XCTAssertEqual(place(0, 0), NSRect(x: 300, y: 580, width: 600, height: 100))
		XCTAssertEqual(place(50, -20), NSRect(x: 350, y: 560, width: 600, height: 100))
		XCTAssertEqual(place(5000, 5000), NSRect(x: 800, y: 800, width: 600, height: 100))
		XCTAssertEqual(place(-5000, -5000), NSRect(x: 0, y: 300, width: 600, height: 100))
	}

	func testLinesWithTheTextComeBeforeLooseMatches() {
		let names = [row("saved.php", "save"), row("some_active.php", "save")]
		let lines = (0..<9).map { row("a.php:\($0)", "") }
		XCTAssertEqual(QuickOpenPanel.mix(names, lines, query: "save").map(\.title),
		               ["saved.php"] + lines.prefix(5).map(\.title) + ["some_active.php"])
		XCTAssertEqual(QuickOpenPanel.mix(names, [], query: "save").map(\.title), names.map(\.title))
	}

	func testExcerpt() {
		let text = "<?php\n\tif (a) {\n\t\tsave();\r\n\t}\nend"
		func lines(_ line: Int) -> [String] { CodeExcerpt(text, line: line, highlight: "save").lines.map { "\($0.number) \($0.text)" } }
		XCTAssertEqual(lines(2), ["1 if (a) {", "2     save();", "3 }"])
		XCTAssertEqual(lines(0), ["0 <?php", "1     if (a) {", "2         save();"])
		XCTAssertEqual(lines(99), ["2         save();", "3     }", "4 end"])
		XCTAssertEqual(CodeExcerpt.line(at: text.utf8.count - 1, in: text), 4)
		XCTAssertEqual(CodeExcerpt("", line: 3, highlight: "").lines.map(\.text), [""])
		// The found text stays in a long line.
		let long = CodeExcerpt(String(repeating: "x", count: 500) + "Save()", line: 0, highlight: "save")
		XCTAssertEqual(long.lines.first?.text, "…" + String(repeating: "x", count: 20) + "Save()")
	}

	func testNoSquareBetweenScrollBars() throws {
		let scroll = FilledScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
		scroll.scrollerStyle = .legacy
		scroll.drawsBackground = false
		scroll.hasVerticalScroller = true
		scroll.hasHorizontalScroller = true
		scroll.documentView = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 900))
		scroll.tile()
		XCTAssertEqual(try XCTUnwrap(scroll.verticalScroller).frame.maxY, 100)
		XCTAssertLessThan(scroll.contentView.frame.maxY, 100)
		let corner = NSPoint(x: 195, y: 95)
		XCTAssertEqual(scroll.subviews.filter { !$0.isHidden && $0.frame.contains(corner) }, [try XCTUnwrap(scroll.verticalScroller)])
	}

	func testEmptyQueryKeepsTheOrderOfTheSources() {
		let titles = QuickOpenPanel.blend([[row("b.php", ""), row("a.php", "")], [row("Zed", "")]], query: " ").map(\.title)
		XCTAssertEqual(titles, ["b.php", "a.php", "Zed"])
	}
}
