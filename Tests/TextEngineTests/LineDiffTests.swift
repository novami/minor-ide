import XCTest
@testable import MinorIDE

final class LineDiffTests: XCTestCase {
	/// Applying the runs to the old lines gives the new ones. The edit count is minimal.
	func testRunsRebuildNewTextMinimally() {
		let a = ["a", "b", "c", "a", "b", "b", "a"], b = ["c", "b", "a", "b", "a", "c"]
		let runs = LineDiff.diff(a, b)
		var rebuilt: [String] = []
		for r in runs where r.kind != .delete { rebuilt += r.kind == .equal ? Array(a[r.old]) : Array(b[r.new]) }
		XCTAssertEqual(rebuilt, b)
		let edits = runs.filter { $0.kind != .equal }.reduce(0) { $0 + $1.old.count + $1.new.count }
		XCTAssertEqual(edits, 5) // the classic Myers example: D = 5
	}

	func testRandomEditsRoundTrip() {
		var rng = SystemRandomNumberGenerator()
		for _ in 0..<2000 {
			let a = (0..<Int.random(in: 0...15, using: &rng)).map { _ in String(Int.random(in: 0...4, using: &rng)) }
			let b = (0..<Int.random(in: 0...15, using: &rng)).map { _ in String(Int.random(in: 0...4, using: &rng)) }
			var rebuilt: [String] = []
			var oldCovered = 0, edits = 0
			for r in LineDiff.diff(a, b) {
				XCTAssertEqual(r.old.lowerBound, oldCovered)
				XCTAssertEqual(r.new.lowerBound, rebuilt.count)
				oldCovered = r.old.upperBound
				if r.kind != .delete { rebuilt += r.kind == .equal ? Array(a[r.old]) : Array(b[r.new]) }
				if r.kind != .equal { edits += r.old.count + r.new.count }
			}
			XCTAssertTrue(rebuilt == b && oldCovered == a.count)
			XCTAssertEqual(edits, a.count + b.count - 2 * longestCommon(a, b), "\(a) \(b)")
		}
	}

	private func longestCommon(_ a: [String], _ b: [String]) -> Int {
		var row = [Int](repeating: 0, count: b.count + 1)
		for x in a {
			var diagonal = 0
			for (j, y) in b.enumerated() {
				let above = row[j + 1]
				row[j + 1] = x == y ? diagonal + 1 : max(above, row[j])
				diagonal = above
			}
		}
		return row[b.count]
	}

	func testEditLimitReplacesEverything() {
		let a = ["same", "a", "b", "c"], b = ["same", "x", "y", "z"]
		XCTAssertEqual(LineDiff.diff(a, b, maxEdits: 6).map(\.kind), [.equal, .delete, .insert])
		XCTAssertEqual(LineDiff.diff(a, b, maxEdits: 5).map(\.kind), [.delete, .insert])
		XCTAssertEqual(LineDiff.diff([], b, maxEdits: 3).map(\.kind), [.insert])
	}

	func testUnifiedHunkWithContext() {
		let a = (1...10).map(String.init)
		var b = a
		b[4] = "five"
		let lines = LineDiff.unified(a, b, context: 2)
		XCTAssertTrue(lines.first?.prefix == "@" && lines.first?.text == "@@ -3,5 +3,5 @@")
		XCTAssertEqual(lines.dropFirst().map { "\($0.prefix)\($0.text)" }, [" 3", " 4", "-5", "+five", " 6", " 7"])
	}
}
