import XCTest
@testable import MinorIDE

@MainActor
final class BreakpointTests: XCTestCase {
	func testBreakpointsFollowEdits() {
		let document = TextDocument(text: "a\n\tb\nc\n")
		let editor = EditorView(document: document)
		var toggled = 0
		document.onBreakpointChange = { toggled += 1 }
		document.toggleBreakpoint(line: 1)
		document.toggleBreakpoint(line: 99)
		XCTAssertEqual(document.breakpoints.map(\.line), [1])
		// A line inserted before the code takes the mark along.
		document.apply(ChangeSet([(2..<2, "x\n")]), from: editor) { _ in editor.selections }
		XCTAssertEqual(document.breakpoints.map(\.line), [2])
		document.toggleBreakpoint(line: 2)
		XCTAssertEqual(document.breakpoints.map(\.line), [])
		XCTAssertEqual(toggled, 2)
	}

	func testCondition() {
		let document = TextDocument(text: "a\nb\n")
		document.setCondition("i > 1", line: 1)
		document.setCondition("i > 2", line: 1)
		XCTAssertEqual(document.breakpoints, [Breakpoint(line: 1, condition: "i > 2")])
		document.toggleBreakpoint(line: 1)
		XCTAssertEqual(document.breakpoints, [])
	}

	func testArguments() {
		XCTAssertEqual(DebugArguments.split(#" -v  "a b" 'c\d' e\ f "" "g\"h\i" "#), ["-v", "a b", #"c\d"#, "e f", "", #"g"h\i"#])
		XCTAssertNil(DebugArguments.split("\"a"))
		XCTAssertNil(DebugArguments.split("a\\"))
	}

	func testTestAtLine() {
		let source = """
		package main

		func TestOne(t *testing.T) {
			run()
		}

		func helper() {
		}

		func Testament() {}
		func TestMain(m *testing.M) {}
		"""
		XCTAssertEqual(DebugTarget.testName(in: source, line: 3), "TestOne")
		for line in [0, 7, 9, 10] { XCTAssertNil(DebugTarget.testName(in: source, line: line), "\(line)") }
	}

	func testStorePerProject() throws {
		let name = "breakpoints-" + UUID().uuidString
		let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
		defer { defaults.removePersistentDomain(forName: name) }
		let store = BreakpointStore(project: URL(fileURLWithPath: "/p"), defaults: defaults)
		let file = URL(fileURLWithPath: "/p/main.go")
		let breakpoints = [Breakpoint(line: 3), Breakpoint(line: 5, condition: "x == 1")]
		store.set(breakpoints, of: file)
		XCTAssertEqual(store.breakpoints(of: file), breakpoints)
		XCTAssertEqual(BreakpointStore(project: URL(fileURLWithPath: "/q"), defaults: defaults).all, [:])
		store.set([], of: file)
		XCTAssertEqual(store.all, [:])
	}
}
