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

	func testDraggingMovesATab() throws {
		let files = (0..<3).map { _ in tab() }
		shell.select(files[0])
		shell.window.setContentSize(NSSize(width: 1000, height: 600))
		shell.tabStrip.reload()
		shell.window.layoutIfNeeded()
		// Two tabs in a row, whatever the language of their names and the saved widths of the panels are.
		let width = try XCTUnwrap(shell.tabStrip.subviews.first { $0.menu != nil }).frame.width
		shell.window.setContentSize(NSSize(width: 1000 - shell.tabStrip.frame.width + 2.5 * width, height: 600))
		shell.window.layoutIfNeeded()
		let order = { self.shell.tabs.map { tab in files.firstIndex { $0 === tab } } }
		let before = order()
		let views = shell.tabStrip.subviews.filter { $0.menu != nil }
			.sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
		XCTAssertEqual(views.count, 3)
		let start = views[0].frame
		func send(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat? = nil) throws {
			let place = shell.tabStrip.convert(NSPoint(x: x, y: y ?? start.midY), to: nil)
			let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: 0,
			                                             windowNumber: shell.window.windowNumber, context: nil,
			                                             eventNumber: 0, clickCount: 1, pressure: 1))
			switch type {
			case .leftMouseDown: views[0].mouseDown(with: event)
			case .leftMouseDragged: views[0].mouseDragged(with: event)
			default: views[0].mouseUp(with: event)
			}
		}
		try send(.leftMouseDown, start.midX)
		try send(.leftMouseDragged, start.midX + 3)
		XCTAssertEqual(views[0].frame, start)
		XCTAssertEqual(order(), before)
		try send(.leftMouseDragged, start.midX + start.width)
		XCTAssertEqual(order(), [before[1], before[0], before[2]])
		// The last place is in the second row.
		shell.window.layoutIfNeeded()
		let last = views[2].frame
		XCTAssertGreaterThan(last.minY, start.minY)
		try send(.leftMouseDragged, last.midX, last.midY)
		XCTAssertEqual(order(), [before[1], before[2], before[0]])
		try send(.leftMouseUp, last.midX, last.midY)
		shell.window.layoutIfNeeded()
		XCTAssertEqual(views[0].frame, last)
		// The next start opens the files in this order.
		XCTAssertEqual(WorkspaceWindow.inTabOrder(files).map(ObjectIdentifier.init), shell.tabs.map(ObjectIdentifier.init))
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

	/// The window closed without a question when a file was shown by two of its tabs.
	func testAFileInTwoTabsAsksBeforeTheWindowCloses() {
		let first = tab(), second = tab()
		second.openInSplit(first.document)
		XCTAssertTrue(shell.unsavedFiles.isEmpty)
		first.editor.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
		XCTAssertFalse(first.asksBeforeClosing) // the other tab keeps the file
		XCTAssertEqual(shell.unsavedFiles.count, 1)
		XCTAssertTrue(shell.unsavedFiles.first?.file === first.document)
		first.document.discardChanges()
	}
}
