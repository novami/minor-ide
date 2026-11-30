import XCTest
@testable import MinorIDE

@MainActor
final class BreakpointTests: XCTestCase {
	func testBreakpointsFollowEdits() {
		let document = TextDocument(text: "a\n\tb\nc\n")
		let editor = EditorView(document: document)
		var toggled = 0
		document.onBreakpointToggle = { toggled += 1 }
		document.toggleBreakpoint(line: 1)
		document.toggleBreakpoint(line: 99)
		XCTAssertEqual(document.breakpointLines, [1])
		// A line inserted before the code takes the mark along.
		document.apply(ChangeSet([(2..<2, "x\n")]), from: editor) { _ in editor.selections }
		XCTAssertEqual(document.breakpointLines, [2])
		document.toggleBreakpoint(line: 2)
		XCTAssertEqual(document.breakpointLines, [])
		XCTAssertEqual(toggled, 2)
	}

	func testStorePerProject() throws {
		let name = "breakpoints-" + UUID().uuidString
		let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
		defer { defaults.removePersistentDomain(forName: name) }
		let store = BreakpointStore(project: URL(fileURLWithPath: "/p"), defaults: defaults)
		let file = URL(fileURLWithPath: "/p/main.go")
		store.set([3, 5], of: file)
		XCTAssertEqual(store.lines(of: file), [3, 5])
		XCTAssertEqual(BreakpointStore(project: URL(fileURLWithPath: "/q"), defaults: defaults).all, [:])
		store.set([], of: file)
		XCTAssertEqual(store.all, [:])
	}
}
