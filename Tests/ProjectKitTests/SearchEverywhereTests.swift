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

	func testEmptyQueryKeepsTheOrderOfTheSources() {
		let titles = QuickOpenPanel.blend([[row("b.php", ""), row("a.php", "")], [row("Zed", "")]], query: " ").map(\.title)
		XCTAssertEqual(titles, ["b.php", "a.php", "Zed"])
	}
}
