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
		XCTAssertNil(defaults.dictionary(forKey: "BreakpointConditions")?[project.path])
	}

	/// The gutter's context menu and the condition popover, driven as by the mouse.
	func testGutterMenuAndConditionPopover() throws {
		let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
		let editor = EditorView(text: "a\nb\nc\n")
		editor.frame = scroll.bounds
		scroll.documentView = editor
		let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
		window.isReleasedWhenClosed = false
		window.contentView = scroll
		defer { window.close() }
		let gutter = try XCTUnwrap(GutterView.install(for: editor))
		editor.document.allowsBreakpoints = true
		window.orderFront(nil)
		scroll.layoutSubtreeIfNeeded()

		func event(_ type: NSEvent.EventType, x: CGFloat, line: Int) throws -> NSEvent {
			let y = editor.y(ofLine: line) + editor.lineHeight / 2
			let point = gutter.convert(CGPoint(x: x, y: gutter.convert(CGPoint(x: 0, y: y), from: editor).y), to: nil)
			return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
			                                        windowNumber: window.windowNumber, context: nil, eventNumber: 0,
			                                        clickCount: 1, pressure: 1))
		}

		gutter.mouseDown(with: try event(.leftMouseDown, x: gutter.bounds.width - 25, line: 1))
		XCTAssertEqual(editor.document.breakpoints.map(\.line), [1])
		let menu = try XCTUnwrap(gutter.menu(for: try event(.rightMouseDown, x: gutter.bounds.width - 25, line: 2)))
		XCTAssertEqual(menu.items.count, 2)
		let before = Set(NSApp.windows.map(ObjectIdentifier.init))
		// The action as the menu sends it. The test application does not dispatch it.
		let item = menu.items[1], target = try XCTUnwrap(item.target as? NSObject)
		target.perform(try XCTUnwrap(item.action), with: item)
		let views = NSApp.windows.filter { !before.contains(ObjectIdentifier($0)) }.compactMap(\.contentView)
		func find<T: NSView>(_ type: T.Type, in view: NSView, where matches: @escaping (T) -> Bool) -> T? {
			if let found = view as? T, matches(found) { return found }
			return view.subviews.lazy.compactMap { find(type, in: $0, where: matches) }.first
		}
		let field = views.lazy.compactMap { find(NSTextField.self, in: $0) { $0.isEditable } }.first
		try XCTUnwrap(field).stringValue = " i > 1 "
		// Return in the field.
		let entered = try XCTUnwrap(field), controller = try XCTUnwrap(entered.target as? NSObject)
		controller.perform(try XCTUnwrap(entered.action), with: entered)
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
