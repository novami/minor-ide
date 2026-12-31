#if DEBUG
import AppKit
import Carbon.HIToolbox

/// Uses the window as a person would: events of the mouse and keys go through the queue of the app, so whatever stands in their way
/// stands in the way here too. Prints OK or FAIL for each step. The projects come from `Tools/clicks.sh`.
@MainActor
final class ClickCheck: NSObject {
	private let app: AppDelegate
	private let pictures: String
	private var failures = 0
	/// The menu that opened last, and what to choose in the next one.
	private var opened: [String]?
	private var wanted: String?

	init(_ app: AppDelegate, pictures: String) {
		self.app = app
		self.pictures = pictures
		super.init()
		NotificationCenter.default.addObserver(self, selector: #selector(menuOpened(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
	}

	func run(_ scene: String) {
		guard let doc = app.documents.last, let project = doc.project, (try? project.setTrusted(true)) != nil else { return print("FAIL no project") }
		setvbuf(stdout, nil, _IOLBF, 0)
		doc.window.setContentSize(NSSize(width: 1300, height: 850))
		doc.window.makeKeyAndOrderFront(nil)
		Self.takeKeys { [weak self] in self?.front }
		wait(2)
		switch scene {
		case "tabs": tabs(project)
		case "tree": tree(project)
		case "git": git(project)
		case "conflict": conflict(project)
		case "stash": stash(project)
		default: check("scene \(scene)", false)
		}
		print("clicks:", scene, failures == 0 ? "all OK" : "\(failures) FAILED")
		exit(failures == 0 ? 0 : 1) // quitting would ask about files left unsaved
	}

	// MARK: Scenes

	private func tabs(_ project: Project) {
		func strip() -> [NSView] {
			all(FileTabStrip.self, in: window.contentView ?? NSView()).first.map { strip in
				strip.subviews.filter { $0.accessibilityRole() == .radioButton && !$0.isHidden }.sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
			} ?? []
		}
		func names() -> [String] { shell.tabs.map(\.tabTitle) }
		func tab(_ name: String) -> NSView? { strip().first { $0.accessibilityLabel()?.hasPrefix(name) == true } }
		func close(_ name: String) -> NSView? { tab(name).flatMap { all(NSButton.self, in: $0).first } }
		func front() -> String { shell.current?.tabTitle ?? "" }
		for name in ["a.txt", "b.txt", "c.txt", "d.txt"] { app.open(project.url.appendingPathComponent(name)) }
		wait(1)
		check("four tabs", names() == ["a.txt", "b.txt", "c.txt", "d.txt"], names())
		click(tab("b.txt"))
		check("a click brings a tab to the front", front() == "b.txt", front())
		check("the editor has the keys then", window.firstResponder === shell.current?.editor)
		write("x")
		check("a letter goes to the tab in front", shell.current?.isEdited == true)
		key("z", .command)
		check("⌘Z takes it back", shell.current?.isEdited == false)
		key(kVK_Tab, .control)
		check("⌃⇥ goes to the next tab", front() == "c.txt", front())
		key(kVK_Tab, [.control, .shift])
		check("⌃⇧⇥ goes back", front() == "b.txt", front())
		key(kVK_ANSI_RightBracket, [.command, .shift])
		check("⇧⌘] goes to the next tab", front() == "c.txt", front())
		key(kVK_ANSI_LeftBracket, [.command, .shift])
		check("⇧⌘[ goes back", front() == "b.txt", front())
		if let from = tab("d.txt"), let to = tab("a.txt") { drag(from, to: to, dx: -10) }
		check("a tab is dragged to the start", names() == ["d.txt", "a.txt", "b.txt", "c.txt"], names())
		check("and is in front", front() == "d.txt", front())
		picture("tabs")
		click(close("a.txt"))
		check("the cross closes a tab behind", names() == ["d.txt", "b.txt", "c.txt"] && front() == "d.txt", names())
		press(tab("c.txt"), .otherMouseDown, .otherMouseUp)
		check("the middle button closes a tab", names() == ["d.txt", "b.txt"], names())
		key("w", .command)
		check("⌘W closes the tab in front", names() == ["b.txt"], names())
		check("the strip is gone with one tab", strip().isEmpty)
		key("t", [.command, .shift])
		check("⇧⌘T opens it again", Set(names()) == ["b.txt", "d.txt"], names())
		app.open(project.url.appendingPathComponent("c.txt"))
		wait(1)
		choose(Strings.window.closeOtherTabs, on: tab("d.txt"))
		check("the menu closes the other tabs", names() == ["d.txt"], names())
		for name in ["a.txt", "b.txt"] {
			app.open(project.url.appendingPathComponent(name))
			wait(0.5)
			write("y")
		}
		choose(Strings.window.closeOtherTabs, on: tab("d.txt"))
		check("closing asks about a file not saved", window.attachedSheet != nil && front() == "a.txt", front())
		click(button(Strings.common.save))
		check("then about the next one", window.attachedSheet != nil && front() == "b.txt", front())
		click(button(Strings.common.cancel))
		check("Cancel keeps it", window.attachedSheet == nil && Set(names()) == ["d.txt", "b.txt"], names())
		click(close("b.txt"))
		click(button(Strings.window.dontSave))
		check("and without saving it closes", names() == ["d.txt"], names())
		check("only the first one was written", output(project, ["diff", "--name-only"]) == "a.txt\n", output(project, ["diff", "--name-only"]))
	}

	private func tree(_ project: Project) {
		guard let sidebar = shell.sidebar else { return check("the tree", false) }
		let outline = sidebar.outline
		func node(_ row: Int) -> String { (outline.item(atRow: row) as? FileNode)?.name ?? "" }
		func rows() -> [String] { (0..<outline.numberOfRows).map(node) }
		func row(_ name: String) -> NSView? { rows().firstIndex(of: name).flatMap { outline.view(atColumn: 0, row: $0, makeIfNecessary: true) } }
		func open() -> [String] { shell.tabs.flatMap(\.documents).compactMap { $0.url?.lastPathComponent } }
		func arrow(_ name: String) -> NSView? { rows().firstIndex(of: name).flatMap { outline.rowView(atRow: $0, makeIfNecessary: true) }.flatMap { all(NSButton.self, in: $0).first } }
		click(arrow("src"))
		check("the arrow opens a folder", rows().contains("Deep.php"), rows())
		click(row("Deep.php"))
		check("a click opens a file", open().last == "Deep.php", open())
		click(arrow("src"))
		check("the arrow closes the folder", !rows().contains("Deep.php"), rows())
		click(row("b.txt"))
		check("another file has its tab", open().contains("b.txt"), open())
		if window.makeFirstResponder(outline) {
			write("c")
			check("a letter chooses a row", node(outline.selectedRow) == "c.txt", node(outline.selectedRow))
			wait(1.2)
			key(kVK_Return)
			check("Return opens it", shell.current?.tabTitle == "c.txt", open())
		}
		choose(Strings.sidebar.openInSplitEditor, on: row("a.txt"))
		check("the menu opens a file in the split", shell.current?.panes.count == 2)
		choose(Strings.welcome.newFile.withEllipsis, on: row("src"))
		check("New File asks for a name", window.attachedSheet != nil)
		write("New.php")
		key(kVK_Return)
		check("and makes it in that folder", exists(project, "src/New.php"))
		check("the tree shows it", rows().contains("New.php"), rows())
		check("and it opens", shell.current?.tabTitle == "New.php", open())
		choose(Strings.sidebar.newFolder, on: row("src"))
		write("inner")
		click(button(Strings.common.ok))
		check("New Folder makes a folder", exists(project, "src/inner"))
		choose(Strings.codeActions.rename.withEllipsis, on: row("c.txt"))
		check("Rename asks", until(5) { self.window.attachedSheet != nil })
		wait(1)
		picture("rename")
		write("renamed.txt", replacing: true)
		wait(1)
		key(kVK_Return)
		check("and renames the file", until(5) { self.exists(project, "renamed.txt") && !self.exists(project, "c.txt") })
		check("the open tab follows", until(3) { open().contains("renamed.txt") }, open())
		dismiss()
		wait(2) // Git has to notice
		choose(Strings.git.addToGit, on: row("renamed.txt"))
		wait(2)
		check("Add to Git adds", output(project, ["diff", "--cached", "--name-only"]).contains("renamed.txt"))
		choose(Strings.sidebar.copyRelativePath, on: row("Deep.php"), only: true)
		choose(Strings.sidebar.findInFolder, on: row("src"))
		check("Find in Folder opens the search", until(3) { project.findInFiles.view.window != nil })
	}

	private func git(_ project: Project) {
		app.documents.last?.showGitChanges(nil)
		let panel = project.git
		let outline = panel.table
		func rows() -> [String] { (0..<outline.numberOfRows).compactMap { (outline.item(atRow: $0) as? GitNode)?.name } }
		func row(_ name: String) -> GitChangeCell? { rows().firstIndex(of: name).flatMap { outline.view(atColumn: 0, row: $0, makeIfNecessary: true) as? GitChangeCell } }
		func staged() -> [String] { output(project, ["diff", "--cached", "--name-only"]).split(separator: "\n").map(String.init).sorted() }
		func settle() { _ = until(5) { !panel.busy && !panel.refreshing }; wait(1) }
		check("the changes are listed", until(8) { rows().contains("b.txt") }, rows())
		settle()
		click(row("a.txt")?.textField)
		check("a click shows the change", until(4) { panel.preview?.window != nil })
		picture("git")
		click(row("a.txt")?.check)
		settle()
		check("the box stages a file", staged() == ["a.txt"], staged())
		click(row("a.txt")?.check)
		settle()
		check("and unstages it", staged().isEmpty, staged())
		window.makeFirstResponder(outline)
		key(kVK_Space)
		settle()
		check("Space stages the chosen file", staged() == ["a.txt"], staged())
		click(row("b.txt")?.textField, .command)
		check("⌘-click chooses both", panel.selectedChanges.count == 2, panel.selectedChanges.map(\.path))
		choose(Strings.git.unstage, on: row("a.txt"))
		settle()
		check("the menu unstages", staged().isEmpty, staged())
		click(button(Strings.git.stageAll, in: panel.view))
		settle()
		check("Stage All stages", staged() == ["a.txt", "b.txt"], staged())
		click(button(Strings.git.unstageAll, in: panel.view))
		settle()
		check("Unstage All unstages", staged().isEmpty, staged())
		choose(Strings.git.discard.withEllipsis, on: row("b.txt"))
		check("Discard asks first", window.attachedSheet != nil)
		click(button(Strings.common.cancel))
		check("Cancel keeps the change", window.attachedSheet == nil && output(project, ["diff", "--name-only"]).contains("b.txt"))
		click(row("a.txt")?.check)
		settle()
		let message = all(NSTextView.self, in: panel.view).first { $0.accessibilityLabel() == Strings.git.message }
		click(message)
		check("a click puts the keys into the message", window.firstResponder === message, String(describing: window.firstResponder))
		write("Work of a click")
		check("Commit can be clicked", button(Strings.git.commit, in: panel.view)?.isEnabled == true, message?.string ?? "")
		click(button(Strings.git.commit, in: panel.view))
		settle()
		check("Commit commits", output(project, ["log", "-1", "--format=%s"]).hasPrefix("Work of a click"))
		check("only the staged file", output(project, ["show", "--format=", "--name-only"]).trimmingCharacters(in: .whitespacesAndNewlines) == "a.txt")
		check("the list is shorter", until(5) { !rows().contains("a.txt") }, rows())
		check("the message is empty", message?.string.isEmpty == true)
		let amend = button(Strings.git.amend, in: panel.view)
		click(amend)
		check("Amend brings the last message", until(3) { message?.string.hasPrefix("Work of a click") == true }, message?.string ?? "")
		click(amend)
		check("and takes it away", message?.string.isEmpty == true, message?.string ?? "")
		click(row("b.txt")?.textField, clicks: 2)
		check("a double click opens the comparison", until(4) { panel.previewWindow?.isVisible == true || panel.compareWindows.contains { $0.window.isVisible } })
	}

	private func conflict(_ project: Project) {
		app.documents.last?.showGitChanges(nil)
		let panel = project.git, outline = panel.table
		func row(_ name: String) -> GitChangeCell? {
			(0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? GitNode)?.name == name }.flatMap { outline.view(atColumn: 0, row: $0, makeIfNecessary: true) as? GitChangeCell }
		}
		check("the bar tells of the conflict", until(8) { !panel.conflictBar.isHidden && panel.conflictBar.next.isEnabled }, panel.conflictBar.label.stringValue)
		wait(1)
		click(row("a.txt")?.textField, clicks: 2)
		check("a double click opens the conflict", until(4) { !panel.conflictWindows.isEmpty })
		panel.conflictWindows.forEach { $0.window.close() }
		wait(0.5)
		click(panel.conflictBar.next)
		check("the button of the bar opens it too", until(4) { panel.conflictWindows.contains { $0.window.isVisible } })
		if let conflict = panel.conflictWindows.first(where: { $0.window.isVisible }), let content = conflict.window.contentView {
			picture("conflict", of: conflict.window)
			let done = button(Strings.conflict.resolveAndStage, in: content), gutters = all(ChangeGutter.self, in: content)
			check("nothing to add before a choice", done?.isEnabled == false)
			if let gutter = gutters.first, let arrow = gutter.arrows.first {
				choose(Strings.conflict.takeOurs, at: gutter.convert(NSPoint(x: gutter.bounds.midX, y: arrow.y + SideBySideView.lineHeight / 2), to: nil), in: conflict.window)
			}
			check("the arrow takes a side", until(2) { done?.isEnabled == true })
			click(done)
			check("the file is added", until(5) { !self.output(project, ["diff", "--name-only", "--diff-filter=U"]).contains("a.txt") })
			check("with what was chosen", (try? String(contentsOf: project.url.appendingPathComponent("a.txt"), encoding: .utf8)) == "one\nours\nthree\n")
		}
		panel.conflictWindows.forEach { $0.window.close() }
		wait(0.5)
		click(panel.conflictBar.abort)
		check("giving up asks", until(3) { self.window.attachedSheet != nil })
		click(button(Strings.git.abortMerge))
		check("and the button gives up", until(6) { panel.conflictBar.isHidden && !panel.isMerging })
	}

	private func stash(_ project: Project) {
		app.documents.last?.showGitChanges(nil)
		let panel = project.git
		_ = until(8) { panel.isRepository && !panel.state.changes.isEmpty && !panel.busy }
		wait(1)
		panel.stashChanges(nil)
		check("Stash asks", until(3) { self.window.attachedSheet != nil })
		write("aside")
		key(kVK_Return)
		check("and puts the changes aside", until(6) { self.output(project, ["stash", "list"]).contains("aside") }, output(project, ["stash", "list"]))
		check("nothing is changed then", until(5) { !panel.state.changes.contains { $0.kind == .modified } })
		panel.showStashes(nil)
		check("the stashes have a window", until(3) { panel.stashWindow?.window.isVisible == true })
		wait(1.5)
		if let window = panel.stashWindow?.window, let content = window.contentView {
			picture("stash", of: window)
			click(button(Strings.stash.pop, in: content))
			check("Pop brings them back", until(6) { self.output(project, ["stash", "list"]).isEmpty && self.output(project, ["diff", "--name-only"]).contains("a.txt") })
		}
	}

	// MARK: Reading

	private var shell: WorkspaceWindow { (app.documents.last { $0.project != nil } ?? app.documents[0]).shell }
	private var window: NSWindow { shell.window }

	private func exists(_ project: Project, _ path: String) -> Bool { FileManager.default.fileExists(atPath: project.url.appendingPathComponent(path).path) }

	private func output(_ project: Project, _ arguments: [String]) -> String {
		let process = Process(), pipe = Pipe()
		process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
		process.arguments = ["--no-optional-locks", "-C", project.url.path] + arguments
		process.standardOutput = pipe
		guard (try? process.run()) != nil else { return "" }
		return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
	}

	/// The button with that title, of the sheet when there is one.
	private func button(_ title: String, in view: NSView? = nil) -> NSButton? {
		(view ?? window.attachedSheet?.contentView).flatMap { all(NSButton.self, in: $0).first { $0.title == title && !$0.isHiddenOrHasHiddenAncestor } }
	}

	private func check(_ name: String, _ ok: Bool, _ found: Any = "") {
		if !ok {
			failures += 1
			picture("fail\(failures)", of: front)
		}
		print(ok ? "OK  " : "FAIL", name, ok ? "" : "– found: \(found)")
	}

	private func picture(_ name: String, of window: NSWindow? = nil) {
		guard let content = (window ?? self.window).contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
		content.drawPicture(in: content.bounds, to: rep)
		try? rep.pngOnWindowBackground?.write(to: URL(fileURLWithPath: pictures.replacingOccurrences(of: ".png", with: "-\(name).png")))
	}

	// MARK: Hands

	/// The window a person would have in front.
	private var front: NSWindow? {
		let shown = NSApp.orderedWindows.first { $0.isVisible && $0.canBecomeKey && !($0 is NSPanel && $0.sheetParent == nil && $0.level != .normal) }
		return shown.map { $0.attachedSheet ?? $0 }
	}

	/// The app runs behind the one the user works in and must not take the keys from it. The system then sends no shortcut and drops
	/// the first click into a window, so AppKit is told that the app is in front.
	private static func takeKeys(_ front: @escaping () -> NSWindow?) {
		func answer(_ type: AnyClass, _ name: Selector, _ block: Any) {
			guard let method = class_getInstanceMethod(type, name) else { return print("FAIL no", name) }
			method_setImplementation(method, imp_implementationWithBlock(block))
		}
		let window: @convention(block) (AnyObject) -> NSWindow? = { _ in front() }
		let isFront: @convention(block) (NSWindow) -> Bool = { $0 === front() }
		let isMain: @convention(block) (NSWindow) -> Bool = { $0 === front()?.sheetParent ?? front() }
		let main: @convention(block) (AnyObject) -> NSWindow? = { _ in front()?.sheetParent ?? front() }
		let yes: @convention(block) (AnyObject) -> Bool = { _ in true }
		answer(NSApplication.self, #selector(getter: NSApplication.keyWindow), window)
		answer(NSApplication.self, #selector(getter: NSApplication.mainWindow), main)
		answer(NSApplication.self, #selector(getter: NSApplication.isActive), yes)
		answer(NSWindow.self, #selector(getter: NSWindow.isKeyWindow), isFront)
		answer(NSWindow.self, #selector(getter: NSWindow.isMainWindow), isMain)
	}

	/// Lets the app handle its events, at most `seconds`, until `done`.
	private func until(_ seconds: Double, _ done: () -> Bool) -> Bool {
		let end = Date().addingTimeInterval(seconds)
		while !done() {
			if Date() > end { return false }
			guard let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.02), inMode: .default, dequeue: true) else { continue }
			// The system gives keys to its own idea of the window in front, which a sheet here never is.
			if event.type == .keyDown || event.type == .keyUp, let sheet = front, sheet.sheetParent != nil, !event.modifierFlags.contains(.command) {
				sheet.sendEvent(event)
				// Return in a field goes on to the default button only there too.
				let text = sheet.firstResponder as? NSTextView
				if event.type == .keyDown, event.keyCode == kVK_Return, sheet.isVisible, text?.isFieldEditor != false { sheet.defaultButtonCell?.performClick(nil) }
			} else {
				NSApp.sendEvent(event)
			}
		}
		return true
	}

	private func wait(_ seconds: Double) { _ = until(seconds) { false } }

	/// Closes what a step has left open, so the next one is not blocked.
	private func dismiss() {
		while let sheet = window.attachedSheet {
			window.endSheet(sheet, returnCode: .cancel)
			wait(0.5)
		}
	}

	private func post(_ type: NSEvent.EventType, _ point: NSPoint, in window: NSWindow, _ modifiers: NSEvent.ModifierFlags = [], clicks: Int = 1) {
		let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
		                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)
		guard let event else { return }
		// The number of the middle button cannot be given otherwise.
		if type == .otherMouseDown || type == .otherMouseUp, let copy = event.cgEvent {
			copy.setIntegerValueField(.mouseEventButtonNumber, value: 2)
			if let middle = NSEvent(cgEvent: copy) { return NSApp.postEvent(middle, atStart: false) }
		}
		NSApp.postEvent(event, atStart: false)
	}

	/// The middle of what is seen of `view`, nil when something else would take the click.
	private func target(_ view: NSView?) -> (NSWindow, NSPoint)? {
		guard let view, let window = view.window, let frame = window.contentView?.superview else {
			check("a click has where to go", false, "no view")
			return nil
		}
		view.scrollToVisible(view.bounds)
		let seen = view.visibleRect.intersection(view.bounds) // what is seen of a view may reach over its bounds
		let point = view.convert(NSPoint(x: seen.midX, y: seen.midY), to: nil)
		let hit = frame.hitTest(point) // in the coordinates of the window, the frame has no view above it
		// A label leaves the click to the row or the tab it is in.
		guard let hit, hit === view || hit.isDescendant(of: view) || view.isDescendant(of: hit) else {
			check("a click has where to go", false, hit.map { "\(type(of: $0)) over \(type(of: view))" } ?? "nothing")
			return nil
		}
		if window.attachedSheet != nil { check("no sheet is in the way", false) }
		return (window, point)
	}

	private func click(_ view: NSView?, _ modifiers: NSEvent.ModifierFlags = [], clicks: Int = 1) {
		guard let (window, point) = target(view) else { return }
		// Texts and the buttons of alerts take the mouse by gestures, which the system feeds only with what comes from a real one.
		if let text = view as? NSTextView { window.makeFirstResponder(text); return wait(0.2) }
		if let button = view as? NSButton, button.target is NSAlert { button.performClick(nil); return wait(0.5) }
		// A finger stays down a moment. The button is let go from a timer, because some views wait for it in a loop of their own.
		for count in 1...clicks {
			post(.leftMouseDown, point, in: window, modifiers, clicks: count)
			let up = Timer(timeInterval: 0.08, repeats: false) { _ in
				MainActor.assumeIsolated { self.post(.leftMouseUp, point, in: window, modifiers, clicks: count) }
			}
			RunLoop.main.add(up, forMode: .common)
			RunLoop.main.add(up, forMode: .eventTracking)
			wait(0.12)
		}
		wait(0.4)
	}

	private func press(_ view: NSView?, _ down: NSEvent.EventType, _ up: NSEvent.EventType) {
		guard let (window, point) = target(view) else { return }
		post(down, point, in: window)
		post(up, point, in: window)
		wait(0.5)
	}

	private func drag(_ view: NSView, to other: NSView, dx: CGFloat) {
		guard let (window, from) = target(view), let (_, to) = target(other) else { return }
		post(.leftMouseDown, from, in: window)
		for step in 1...10 {
			let part = CGFloat(step) / 10
			post(.leftMouseDragged, NSPoint(x: from.x + (to.x + dx - from.x) * part, y: from.y + (to.y - from.y) * part), in: window)
		}
		post(.leftMouseUp, NSPoint(x: to.x + dx, y: to.y), in: window)
		wait(0.5)
	}

	/// The keys of the user's layout: the letter Z is elsewhere on a Czech one than on an American.
	private lazy var codes: [String: Int] = (0..<50).reduce(into: [:]) { codes, code in
		if let letter = Self.letters(code, []) { codes[letter] = codes[letter] ?? code }
	}

	private static func event(_ code: Int, _ modifiers: NSEvent.ModifierFlags, isDown: Bool = true) -> NSEvent? {
		guard let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: isDown) else { return nil }
		event.flags = CGEventFlags(rawValue: UInt64(modifiers.rawValue))
		return NSEvent(cgEvent: event)
	}

	private static func letters(_ code: Int, _ modifiers: NSEvent.ModifierFlags) -> String? { event(code, modifiers)?.charactersIgnoringModifiers }

	/// A shortcut with a letter.
	private func key(_ letter: String, _ modifiers: NSEvent.ModifierFlags) {
		if let code = codes[letter] { key(code, modifiers) } else { check("the layout has “\(letter)”", false) }
	}

	private func key(_ code: Int, _ modifiers: NSEvent.ModifierFlags = []) {
		guard !modifiers.isEmpty else { return send(code, Self.letters(code, []) ?? "") }
		// As the keyboard sends it, the system finds the shortcut by the key itself.
		for isDown in [true, false] { Self.event(code, modifiers, isDown: isDown).map { NSApp.postEvent($0, atStart: false) } }
		wait(0.4)
	}

	private func send(_ code: Int, _ characters: String, _ modifiers: NSEvent.ModifierFlags = []) {
		let window = front ?? window
		for type in [NSEvent.EventType.keyDown, .keyUp] {
			let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
			                             windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
			                             isARepeat: false, keyCode: UInt16(code))
			if let event { NSApp.postEvent(event, atStart: false) }
		}
		wait(characters.count == 1 && modifiers.isEmpty ? 0.1 : 0.4)
	}

	/// Types into what has the keys.
	private func write(_ text: String, replacing: Bool = false) {
		if replacing { key("a", .command) }
		for letter in text { send(letter == " " ? kVK_Space : kVK_ANSI_A, String(letter)) }
	}

	/// Opens the menu of `view` with the right button and chooses `title`.
	private func choose(_ title: String, on view: NSView?, only opens: Bool = false) {
		guard let (window, point) = target(view) else { return }
		choose(title, at: point, in: window, with: .rightMouseDown, only: opens)
	}

	private func choose(_ title: String, at point: NSPoint, in window: NSWindow, with press: NSEvent.EventType = .leftMouseDown, only opens: Bool = false) {
		opened = nil
		wanted = opens ? nil : title
		post(press, point, in: window)
		_ = until(3) { self.opened != nil }
		check("the menu has “\(title)”", opened?.contains(title) == true, opened ?? ["no menu"])
		wait(0.8)
	}

	@objc private func menuOpened(_ note: Notification) {
		guard let menu = note.object as? NSMenu, menu !== NSApp.mainMenu else { return }
		perform(#selector(answer(_:)), with: menu, afterDelay: 0.3, inModes: [.common, .eventTracking]) // filled only after this
	}

	/// The arrow keys and Return, the menu itself then does what it would for a person.
	@objc private func answer(_ menu: NSMenu) {
		opened = menu.items.map(\.title)
		let choice = menu.items.filter { !$0.isSeparatorItem && $0.isEnabled }.firstIndex { $0.title == wanted }
		wanted = nil
		func press(_ code: Int, _ scalar: Int) {
			guard let letter = UnicodeScalar(scalar).map(String.init) else { return }
			let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: scalar > 0xF000 ? [.function, .numericPad] : [], timestamp: ProcessInfo.processInfo.systemUptime,
			                             windowNumber: 0, context: nil, characters: letter, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: UInt16(code))
			if let event { NSApp.postEvent(event, atStart: false) }
		}
		guard let choice else { return press(kVK_Escape, 27) }
		for _ in 0...choice { press(kVK_DownArrow, NSDownArrowFunctionKey) }
		press(kVK_Return, 13)
	}
}
#endif
