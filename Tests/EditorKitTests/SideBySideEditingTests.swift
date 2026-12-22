import XCTest
@testable import MinorIDE

@MainActor
final class SideBySideEditingTests: XCTestCase {
	private func make(old: String, new: String) throws -> (SideBySideView, BandTextView) {
		let view = SideBySideView(oldLabel: "old", newLabel: "new")
		view.isEditable = true
		view.show(old: old, new: new)
		func all(_ v: NSView) -> [BandTextView] { (v as? BandTextView).map { [$0] } ?? v.subviews.flatMap(all) }
		return (view, try XCTUnwrap(all(view).first(where: \.isEditable)))
	}

	func testGapsAreNotPartOfTheText() throws {
		let (view, text) = try make(old: "a\nb\nc\nd\ne", new: "a\nd")
		XCTAssertEqual(text.string, "a\n\n\nd\n")
		XCTAssertEqual(text.realLines().map(\.text), ["a", "d"])
		// Typing into a gap makes it a line, Return after one adds an empty line.
		text.setSelectedRange(NSRange(location: 2, length: 0))
		text.insertText("X", replacementRange: NSRange(location: NSNotFound, length: 0))
		text.insertNewline(nil)
		view.finishEditing()
		XCTAssertEqual(view.newLines, ["a", "X", "", "d"])
	}

	func testDeletingJoinsAcrossGaps() throws {
		var (view, text) = try make(old: "a\nb\nc\nd", new: "a\nd")
		text.setSelectedRange(NSRange(location: 4, length: 0))
		text.deleteBackward(nil)
		view.finishEditing()
		XCTAssertEqual(view.newLines, ["ad"])
		(view, text) = try make(old: "a\nb\nc\nd", new: "a\nd")
		text.setSelectedRange(NSRange(location: 1, length: 0))
		text.deleteForward(nil)
		view.finishEditing()
		XCTAssertEqual(view.newLines, ["ad"])
	}

	func testUndoTakesTypingBack() throws {
		let (view, text) = try make(old: "a\nb", new: "a")
		let item = NSMenuItem(title: "", action: Selector(("undo:")), keyEquivalent: "")
		XCTAssertFalse(text.validateMenuItem(item))
		text.insertText("X", replacementRange: NSRange(location: 0, length: 0))
		XCTAssertTrue(text.validateMenuItem(item))
		text.undo(nil)
		XCTAssertEqual(view.newLines, ["a"])
		text.redo(nil)
		XCTAssertEqual(view.newLines, ["Xa"])
	}

	func testUndoShowsTheTextBefore() throws {
		let (view, text) = try make(old: "one\ntwo\nfour\nfive", new: "one\ntwo of mine\nfour\nfive")
		text.insertText("typed\n", replacementRange: NSRange(location: 0, length: 0))
		view.finishEditing()
		text.undo(nil)
		XCTAssertEqual(text.string, "one\ntwo of mine\nfour\nfive")
		XCTAssertEqual(text.realLines().map(\.text), view.newLines)
	}

	func testCopyLeavesGapsOut() throws {
		let (_, text) = try make(old: "a\nb\nc\nd", new: "a\nd")
		text.selectAll(nil)
		let pasteboard = NSPasteboard.withUniqueName()
		defer { pasteboard.releaseGlobally() }
		XCTAssertTrue(text.writeSelection(to: pasteboard, types: [.string]))
		XCTAssertEqual(pasteboard.string(forType: .string), "a\nd")
	}
}
