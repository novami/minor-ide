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

	func testTestAroundLine() {
		let source = """
		package main

		// TestOne has a comment.
		func TestOne(t *testing.T) {
			text := `
		}
		func TestHidden(t *testing.T) {`
			t.Run("a b/c.d", func(t *testing.T) {
				// }
				t.Run("inner", func(t *testing.T) {})
			})
			for _, c := range cases {
				t.Run(c.name, func(t *testing.T) {
					t.Run("deep", func(t *testing.T) {})
				})
			}
		}

		func helper() {}
		func Testament(t *testing.T) {}
		func TestMain(m *testing.M) {}
		"""
		let one = "^TestOne$", outer = one + #"/^a_b$/^c\.d$"#
		for (line, expected) in [(2, one), (3, one), (6, one), (7, outer), (8, outer), (9, outer + "/^inner$"), (13, one), (16, one)] {
			XCTAssertEqual(GoTestLocator.pattern(in: source, line: line), expected, "\(line)")
		}
		for line in [0, 1, 17, 18, 19, 20] { XCTAssertNil(GoTestLocator.pattern(in: source, line: line), "\(line)") }
	}

	func testSecretArguments() throws {
		XCTAssertEqual(DebugArguments.masked(["-v", "--password", "x", "--api-key=y", "DB_TOKEN=z", "--token", "-v",
		                                      "postgres://me:pw@host/db", "port=1"]),
		               ["-v", "--password", "•••", "--api-key=•••", "DB_TOKEN=•••", "--token", "-v",
		                "postgres://me:•••@host/db", "port=1"])
		let name = "arguments-" + UUID().uuidString
		let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
		defer { defaults.removePersistentDomain(forName: name) }
		let folder = URL(fileURLWithPath: "/" + name), store = DebugArguments(defaults: defaults)
		store.set("-v", of: folder)
		store.set("--token abc", of: folder)
		XCTAssertEqual(store.text(of: folder), "--token abc")
		XCTAssertNil(defaults.dictionary(forKey: "DebugArguments")?[folder.path])
		store.set("", of: folder)
		XCTAssertEqual(store.text(of: folder), "")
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
