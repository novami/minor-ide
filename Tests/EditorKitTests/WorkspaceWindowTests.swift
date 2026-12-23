import AppKit
import XCTest
@testable import MinorIDE

/// The tabs of a project share one window, only the editor changes with them.
@MainActor
final class WorkspaceWindowTests: XCTestCase {
	private var root: URL!
	private var project: Project!
	private var shell: WorkspaceWindow!

	override func setUp() async throws {
		root = FileManager.default.temporaryDirectory.appendingPathComponent("Workspace-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		project = Project(root: root)
		shell = WorkspaceWindow(project: project)
	}

	override func tearDown() async throws {
		project.close()
		try? FileManager.default.removeItem(at: root)
	}

	private func tab(_ text: String = "text") -> DocumentWindow { DocumentWindow(document: FileDocument(text: text), in: shell) }

	func testOnlyTheEditorChangesWithTheTab() throws {
		let first = tab(), second = tab()
		XCTAssertTrue(shell.current === first)
		let panels = [shell.sidebar, shell.bottomPanel, shell.rightPanel].map { $0 as NSView? }
		shell.window.makeFirstResponder(try XCTUnwrap(shell.sidebar).outline)
		shell.select(second)
		XCTAssertTrue(first.window === second.window)
		XCTAssertTrue(shell.window.delegate === second)
		XCTAssertTrue(shell.window.firstResponder === second.editor)
		XCTAssertNil(first.editor.window)
		for panel in panels { XCTAssertTrue(try XCTUnwrap(panel).window === shell.window) }
		let commands = shell.window.toolbar?.items.filter { $0.itemIdentifier == WorkspaceWindow.runItem } ?? []
		XCTAssertFalse(commands.isEmpty)
		XCTAssertTrue(commands.allSatisfy { $0.target === second })
	}

	func testATabKeepsItsPlaceInTheText() throws {
		let long = tab((0..<500).map { "line \($0)\n" }.joined()), other = tab()
		shell.window.setContentSize(NSSize(width: 1000, height: 600))
		shell.window.layoutIfNeeded()
		long.editor.moveCaret(to: 40)
		long.editor.reveal(line: 300)
		let clip = try XCTUnwrap(long.editor.superview as? NSClipView)
		let place = clip.bounds.origin
		XCTAssertGreaterThan(place.y, 0)
		let caret = long.editor.caret
		shell.select(other)
		shell.window.setContentSize(NSSize(width: 900, height: 600))
		shell.window.layoutIfNeeded()
		shell.select(long)
		shell.window.layoutIfNeeded()
		XCTAssertEqual(clip.bounds.origin, place)
		XCTAssertEqual(long.editor.caret, caret)
	}

	/// A new tab showed a horizontal scroller over its last line, with nothing to scroll to.
	func testANewTabHasNoNeedlessScroller() throws {
		_ = tab()
		shell.window.setContentSize(NSSize(width: 1500, height: 600))
		shell.window.layoutIfNeeded()
		let second = tab("short\n")
		try XCTUnwrap(second.editor.enclosingScrollView).scrollerStyle = .legacy
		shell.select(second)
		shell.window.layoutIfNeeded()
		let scroll = try XCTUnwrap(second.editor.enclosingScrollView)
		XCTAssertLessThanOrEqual(second.editor.frame.width, scroll.contentSize.width)
		XCTAssertTrue(scroll.horizontalScroller?.isHidden ?? true)
	}

	func testClosingATabShowsItsNeighbour() {
		let first = tab(), second = tab(), third = tab()
		XCTAssertEqual(shell.tabs.count, 3)
		shell.select(second)
		var closed = 0
		second.onClosed = { closed += 1 }
		let next = shell.tabs.firstIndex { $0 === second }.map { $0 + 1 < 3 ? shell.tabs[$0 + 1] : shell.tabs[$0 - 1] }
		shell.close([second])
		XCTAssertEqual(closed, 1)
		XCTAssertTrue(shell.current === next)
		XCTAssertTrue(shell.tabs.contains { $0 === first } && shell.tabs.contains { $0 === third })
		shell.selectTab(movedBy: 1)
		XCTAssertFalse(shell.current === next)
		shell.selectTab(movedBy: 1)
		XCTAssertTrue(shell.current === next)
	}

	func testCloseCommandTakesThePaneThenTheTab() {
		_ = tab()
		let second = tab()
		shell.select(second)
		second.split(vertical: true)
		let command = NSMenuItem()
		shell.window.performClose(command)
		XCTAssertEqual(second.panes.count, 1)
		XCTAssertEqual(shell.tabs.count, 2)
		shell.window.performClose(command)
		XCTAssertEqual(shell.tabs.count, 1)
	}

	func testAClosedTabIsFreed() {
		_ = tab()
		weak var closed: DocumentWindow?
		weak var editor: EditorView?
		autoreleasepool {
			let second = tab()
			(closed, editor) = (second, second.editor)
			shell.select(second)
			shell.close([second])
		}
		RunLoop.main.run(until: Date().addingTimeInterval(0.1))
		XCTAssertNil(closed)
		XCTAssertNil(editor)
	}

	/// The project opens again with the file that was in front.
	func testClosingTheWindowClosesTheTabInFrontLast() {
		let first = tab(), second = tab()
		var order: [String] = []
		first.onClosed = { order.append("first") }
		second.onClosed = { order.append("second") }
		shell.window.close()
		XCTAssertEqual(order, ["second", "first"])
		XCTAssertTrue(shell.tabs.isEmpty)
	}

	func testTheWindowShowsUnsavedChangesOfEveryTab() {
		let first = tab(), second = tab()
		first.editor.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
		shell.select(second)
		XCTAssertTrue(first.isEdited)
		XCTAssertFalse(second.isEdited)
		XCTAssertTrue(shell.window.isDocumentEdited)
		XCTAssertTrue(first.asksBeforeClosing)
		first.document.discardChanges()
		first.updateTitle()
		XCTAssertFalse(shell.window.isDocumentEdited)
	}
}
