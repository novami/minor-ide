import AppKit
import XCTest
@testable import MinorIDE

@MainActor
final class DiffTextTests: XCTestCase {
	private let patch = """
	- a list in the message
	diff --git a/q.sql b/q.sql
	index 1111111..2222222 100644
	--- a/q.sql
	+++ b/q.sql
	@@ -4,2 +4,2 @@
	--- old comment
	+SELECT name FROM t;
	 end
	"""

	/// Each shown line with its row color and numbers.
	private func lines(_ text: NSAttributedString) -> [String] {
		var result: [String] = []
		text.string.enumerateSubstrings(in: text.string.startIndex..., options: .byLines) { line, range, _, _ in
			let at = NSRange(range, in: text.string).location
			guard at < text.length else { return }
			let color = text.attribute(.diffRow, at: at, effectiveRange: nil) as? NSColor
			let mark = color == NSColor.systemRed.withAlphaComponent(0.18) ? "removed" :
				color == NSColor.systemGreen.withAlphaComponent(0.18) ? "added" : "-"
			let numbers = (text.attribute(.diffNumbers, at: at, effectiveRange: nil) as? String)?
				.split(separator: " ").joined(separator: "/") ?? ""
			result.append("\(mark) \(numbers)|\(line ?? "")")
		}
		return result
	}

	/// The technical header is gone, only lines of a hunk are changes and have numbers.
	func testPatch() {
		let expected = [
			"- |- a list in the message",
			"- |q.sql",
			"- |@@ -4,2 +4,2 @@",
			"removed 4|-- old comment",
			"added 4|SELECT name FROM t;",
			"- 5/5|end",
		]
		XCTAssertEqual(lines(DiffText.patch(patch)), expected)
		XCTAssertEqual(lines(DiffText.patch(patch.replacingOccurrences(of: "\n", with: "\r\n"))), expected)
		XCTAssertEqual(DiffText.fileName("diff --git a/old.txt b/new.txt"), "old.txt → new.txt")
	}

	/// A hunk header in the commit message or a huge start number must not trap on overflow.
	func testHostileHunkHeader() {
		let message = "@@ -9223372036854775807 +9223372036854775807 @@\nx\n"
		XCTAssertFalse(DiffText.patch(message).string.isEmpty)
		let inFile = "diff --git a/a b/a\n@@ -9223372036854775807 +9223372036854775807 @@\n+x\n y\n"
		XCTAssertFalse(DiffText.patch(inFile).string.isEmpty)
	}

	func testChangedWordIsMarked() {
		let text = DiffText.patch("@@ -1 +1 @@\n-let total = sum(items)\n+let total = count(items)")
		let word = (text.string as NSString).range(of: "count")
		XCTAssertNotNil(text.attribute(.backgroundColor, at: word.location, effectiveRange: nil))
		XCTAssertNil(text.attribute(.backgroundColor, at: word.location - 4, effectiveRange: nil))
	}

	func testScrollableViewPaintsRows() {
		XCTAssertTrue(DiffTextView.scrollableTextView().documentView is DiffTextView)
	}
}
