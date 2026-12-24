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

	func testLogMessages() throws {
		XCTAssertEqual(LogMessage.parts(of: "a {f({b})}{c} {} {d"), [.text("a "), .expression("f({b})"), .expression("c"), .text(" {} {d")])
		XCTAssertEqual(LogMessage.parts(of: "id = {$user->id}"), [.text("id = "), .expression("$user->id")])
		let defaults = try XCTUnwrap(UserDefaults(suiteName: "log-" + UUID().uuidString)), file = URL(fileURLWithPath: "/p/a.php")
		let store = BreakpointStore(project: URL(fileURLWithPath: "/p"), defaults: defaults)
		let list = [Breakpoint(line: 1, condition: "$a"), Breakpoint(line: 3, log: "{$a}"), Breakpoint(line: 5)]
		store.set(list, of: file)
		XCTAssertEqual(store.breakpoints(of: file), list)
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
		store.set("-p abc", of: folder, remember: false)
		XCTAssertTrue(store.isPrivate(folder))
		XCTAssertNil(defaults.dictionary(forKey: "DebugArguments")?[folder.path])
		store.set("-v", of: folder, mode: .tests)
		XCTAssertEqual([store.text(of: folder), store.text(of: folder, mode: .tests)], ["-p abc", "-v"])
		store.set("", of: folder)
		XCTAssertEqual(store.text(of: folder), "")
	}

	func testTestLine() {
		let pattern = #"^TestA$/^it's$"#
		let line = DebugArguments.testLine(remembered: "-x", pattern: pattern)
		XCTAssertEqual(DebugArguments.split(line), ["-test.run", pattern, "-test.v"])
		let narrowed = "-test.run '^TestB$/^case$'"
		XCTAssertEqual(DebugArguments.testLine(remembered: narrowed, pattern: "^TestB$"), narrowed)
		XCTAssertEqual(DebugArguments.testLine(remembered: narrowed, pattern: nil), narrowed)
		XCTAssertNotEqual(DebugArguments.testLine(remembered: narrowed, pattern: "^TestC$"), narrowed)
	}

	func testSecretExpressionsAreNotStored() throws {
		let name = "secrets-" + UUID().uuidString
		let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
		defer { defaults.removePersistentDomain(forName: name) }
		let project = URL(fileURLWithPath: "/" + name), file = project.appendingPathComponent("main.go")
		let secret = #"password == "x""#
		WatchStore(project: project, defaults: defaults).set([secret, "len(token)"])
		XCTAssertEqual(WatchStore(project: project, defaults: defaults).all, ["len(token)"])
		let breakpoints = [Breakpoint(line: 1, condition: secret)]
		BreakpointStore(project: project, defaults: defaults).set(breakpoints, of: file)
		XCTAssertEqual(BreakpointStore(project: project, defaults: defaults).breakpoints(of: file), breakpoints)
		XCTAssertFalse(BreakpointStore(project: project, defaults: defaults).stopsOnExceptions)
		BreakpointStore(project: project, defaults: defaults).stopsOnExceptions = true
		XCTAssertTrue(BreakpointStore(project: project, defaults: defaults).stopsOnExceptions)
		XCTAssertFalse(BreakpointStore(project: file, defaults: defaults).stopsOnExceptions)
		XCTAssertNil(defaults.dictionary(forKey: "BreakpointConditions")?[project.path])
	}

	/// The gutter's context menu and the condition controller. No window or popover: a real one made CI test processes die.
	func testGutterMenuAndConditionController() throws {
		let editor = EditorView(text: "a\nb\nc\n")
		editor.document.allowsBreakpoints = true
		editor.document.toggleBreakpoint(line: 1)
		XCTAssertEqual(editor.document.breakpoints.map(\.line), [1])
		let controller = BreakpointConditionController(editor: editor, line: 2, popover: nil)
		controller.loadViewIfNeeded()
		let field = try XCTUnwrap(controller.view.subviews.lazy.compactMap { $0 as? NSTextField }.first { $0.isEditable })
		XCTAssertEqual(field.cell?.wraps, false)
		field.stringValue = " i > 1 "
		// Return in the field.
		controller.perform(try XCTUnwrap(field.action), with: field)
		XCTAssertEqual(editor.document.breakpoints, [Breakpoint(line: 1), Breakpoint(line: 2, condition: "i > 1")])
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
