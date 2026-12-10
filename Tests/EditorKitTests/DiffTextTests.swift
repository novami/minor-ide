import AppKit
import XCTest
@testable import MinorIDE

@MainActor
final class DiffTextTests: XCTestCase {
	/// A list in the message and the file names are not changes, a removed SQL comment is.
	func testOnlyLinesOfAHunkAreChanges() {
		let patch = """
		- a list in the message
		diff --git a/q.sql b/q.sql
		--- a/q.sql
		+++ b/q.sql
		@@ -1 +1 @@
		--- old comment
		+SELECT 1;
		"""
		let text = DiffText.patch(patch)
		var colored: [String] = []
		text.string.enumerateSubstrings(in: text.string.startIndex..., options: .byLines) { line, range, _, _ in
			let color = text.attribute(.diffRow, at: NSRange(range, in: text.string).location, effectiveRange: nil) as? NSColor
			if color == NSColor.systemRed.withAlphaComponent(0.18) { colored.append("removed " + (line ?? "")) }
			if color == NSColor.systemGreen.withAlphaComponent(0.18) { colored.append("added " + (line ?? "")) }
		}
		XCTAssertEqual(colored, ["removed --- old comment", "added +SELECT 1;"])
	}

	func testScrollableViewPaintsRows() {
		XCTAssertTrue(DiffTextView.scrollableTextView().documentView is DiffTextView)
	}
}
