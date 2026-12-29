import AppKit
import XCTest
@testable import MinorIDE

/// Bugs found by hand in the running app, which offscreen snapshots did not show.
@MainActor
final class WindowRegressionTests: XCTestCase {
	func editorInScrollView(width: CGFloat) -> (EditorView, NSScrollView) {
		let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 0, height: 0))
		scroll.hasVerticalScroller = true
		let e = EditorView(text: "a\nb")
		scroll.documentView = e
		GutterView.install(for: e)
		e.updateSize()
		scroll.frame = NSRect(x: 0, y: 0, width: width, height: 300)
		scroll.layoutSubtreeIfNeeded()
		return (e, scroll)
	}

	/// The editor was laid out at width 0 and never widened: the clip view does not resize it.
	func testEditorWidthFollowsScrollView() {
		let (e, scroll) = editorInScrollView(width: 600)
		XCTAssertTrue(e.frame.width > 400)
		scroll.frame.size.width = 900
		scroll.layoutSubtreeIfNeeded()
		XCTAssertTrue(e.frame.width > 700)
	}

	/// A short text left the clip view's lower part outside the editor, so clicks there missed it.
	func testEditorFillsScrollViewHeight() {
		let (e, scroll) = editorInScrollView(width: 600)
		XCTAssertTrue(e.frame.height >= scroll.contentSize.height)
	}

	/// A file changed in Git after its row was drawn kept the old colour of its name.
	func testTreeShowsAColorSetLater() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("TreeColor-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: root) }
		try Data().write(to: root.appendingPathComponent("a.php"))
		let sidebar = ProjectSidebar(project: Project(root: root))
		sidebar.frame = NSRect(x: 0, y: 0, width: 200, height: 300)
		sidebar.layoutSubtreeIfNeeded()
		let cell = try XCTUnwrap(sidebar.outline.view(atColumn: 0, row: 1, makeIfNecessary: true) as? TreeCell)
		// The system dims this one in a window behind others.
		XCTAssertNil(cell.textField)
		_ = cell.label?.attributedStringValue
		cell.gitColor = .systemGreen
		XCTAssertEqual(cell.label?.stringValue, "a.php")
		XCTAssertEqual(cell.label?.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .systemGreen)
	}

	/// Letters typed in the tree select the file whose name starts with them.
	func testTreeSelectsTypedName() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("TreeTyping-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: root) }
		for name in ["a.php", "b.php", "c.php"] { try Data().write(to: root.appendingPathComponent(name)) }
		let sidebar = ProjectSidebar(project: Project(root: root))
		sidebar.frame = NSRect(x: 0, y: 0, width: 200, height: 300)
		sidebar.layoutSubtreeIfNeeded()
		let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
		                                           windowNumber: 0, context: nil, characters: "c", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8))
		sidebar.outline.keyDown(with: event)
		XCTAssertEqual(sidebar.outline.selectedRow, 3)
	}

	/// The start of the lines slid under the line numbers when the editor was split or jumped to a place.
	func testLinesStartBesideTheGutter() throws {
		let text = "<?php\n" + (0..<200).map { "\t$value\($0) = " + String(repeating: "x", count: 90) + ";\n" }.joined()
		let window = DocumentWindow(document: FileDocument(text: text))
		window.window.setContentSize(NSSize(width: 1000, height: 600))
		window.window.layoutIfNeeded()
		func check(_ step: String) throws {
			for pane in window.panes {
				let clip = try XCTUnwrap(pane.editor.superview as? NSClipView)
				XCTAssertEqual(clip.bounds.minX, -clip.contentInsets.left, accuracy: 0.5, step)
			}
		}
		window.editor.reveal(line: 100)
		try check("jump")
		window.openInSplit(FileDocument(text: text))
		window.window.layoutIfNeeded()
		try check("another file in the split")
		window.panes.forEach { $0.editor.reveal(line: 150) }
		try check("jump in the split")
		window.closeEditorSplit(nil)
		window.split(vertical: true)
		window.window.layoutIfNeeded()
		try check("the same file in the split")
	}

	/// Unclipped (macOS 14 default) the gutter's layer grew over the text and hid it.
	func testGutterAndEditorClipToBounds() {
		let (e, _) = editorInScrollView(width: 600)
		XCTAssertTrue(e.clipsToBounds)
		XCTAssertEqual(e.gutter?.clipsToBounds, true)
	}

	/// A discrete animation needs one key time more than values, else the caret never blinks.
	func testCaretBlinkAnimationIsValid() throws {
		let e = EditorView(text: "x")
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
		window.contentView = e
		window.makeFirstResponder(e)
		e.updateCaretsIfNeeded()
		guard let blink = e.caretLayer.animation(forKey: "blink") as? CAKeyframeAnimation else { return } // hidden carets do not blink
		XCTAssertEqual(blink.keyTimes?.count, (blink.values?.count ?? 0) + 1)
	}
}
