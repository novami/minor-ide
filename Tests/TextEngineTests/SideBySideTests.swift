import XCTest
@testable import MinorIDE

final class SideBySideTests: XCTestCase {
	func testRowsPairChangedLinesAndPadTheShorterSide() {
		let (rows, blocks) = SideBySide.layout(["a", "b", "c", "d"], ["a", "x", "y", "z", "d"])
		XCTAssertEqual(blocks, [SideBySide.Block(old: 1..<3, new: 1..<4)])
		XCTAssertEqual(rows.count, 5)
		XCTAssertEqual(rows[3], SideBySide.Row(old: nil, new: 3, block: 0))
		XCTAssertEqual(rows[4], SideBySide.Row(old: 3, new: 4, block: nil))
	}

	func testRevertPutsTheOldLinesBack() {
		let a = ["a", "b", "c"], b = ["a", "X", "c", "d"]
		let (_, blocks) = SideBySide.layout(a, b)
		XCTAssertEqual(blocks.count, 2)
		let once = SideBySide.revert(blocks[0], old: a, new: b)
		XCTAssertEqual(once, ["a", "b", "c", "d"])
		XCTAssertEqual(SideBySide.revert(blocks[1], old: a, new: once), a)
	}

	func testChangedWords() {
		let r = SideBySide.changedRanges("let value = 1", "let other = 1")
		XCTAssertEqual(r.old, [4..<9])
		XCTAssertEqual(r.new, [4..<9])
	}
}
