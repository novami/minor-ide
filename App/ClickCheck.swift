#if DEBUG
import AppKit
import Carbon.HIToolbox

/// Uses the window as a person would: events of the mouse and keys go through the queue of the app, so whatever stands in their way
/// stands in the way here too. Prints OK or FAIL for each step. The projects come from `Tools/clicks.sh`.
@MainActor
final class ClickCheck: NSObject {
	let app: AppDelegate
	private let pictures: String
	var failures = 0
	/// The menu that opened last, and what to choose in the next one.
	var opened: [String]?
	var wanted: String?
	/// The item the menu sent.
	var chosen: String?
	var steps = 0
	/// The lock of `alone`.
	var turn: Int32 = -1

	init(_ app: AppDelegate, pictures: String) {
		self.app = app
		self.pictures = pictures
		super.init()
		NotificationCenter.default.addObserver(self, selector: #selector(menuOpened(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(menuSent(_:)), name: NSMenu.didSendActionNotification, object: nil)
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
		case "editor": editor(project)
		case "database": database(project)
		case "debug": debug(project)
		case "php": php(project)
		case "tests": tests(project)
		case "settings": settings(project)
		case "templates": templates(project)
		case "latte": latte(project)
		default: check("scene \(scene)", false)
		}
		print("clicks:", scene, failures == 0 ? "all OK" : "\(failures) FAILED")
		exit(failures == 0 ? 0 : 1) // quitting would ask about files left unsaved
	}

	// MARK: Scenes

	func tabs(_ project: Project) {
		func strip() -> [NSView] {
			all(FileTabStrip.self, in: window.contentView ?? NSView()).first.map { strip in
				strip.subviews.filter { $0.accessibilityRole() == .radioButton && !$0.isHidden }.sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
			} ?? []
		}
		func names() -> [String] { shell.tabs.map(\.tabTitle) }
		func tab(_ name: String) -> NSView? { strip().first { $0.accessibilityLabel()?.hasPrefix(name) == true } }
		func close(_ name: String) -> NSView? { tab(name).flatMap { all(NSButton.self, in: $0).first } }
		func front() -> String { shell.current?.tabTitle ?? "" }
		let low = shell.bottomHeight
		check("the bottom panel has room at the first start", low > 230, low)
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

	func tree(_ project: Project) {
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
		// The state of Git is read less often where reading takes long.
		check("Git notices the new name", until(15) { !project.fileKinds.untracked(at: project.url.appendingPathComponent("renamed.txt")).isEmpty })
		choose(Strings.git.addToGit, on: row("renamed.txt"))
		wait(2)
		check("Add to Git adds", output(project, ["diff", "--cached", "--name-only"]).contains("renamed.txt"))
		choose(Strings.sidebar.copyRelativePath, on: row("Deep.php"), only: true)
		choose(Strings.sidebar.findInFolder, on: row("src"))
		check("Find in Folder opens the search", until(3) { project.findInFiles.view.window != nil })
	}

	func git(_ project: Project) {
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

	func conflict(_ project: Project) {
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

	func stash(_ project: Project) {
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

	func editor(_ project: Project) {
		func editor() -> EditorView? { shell.current?.editor }
		func front() -> String { shell.current?.tabTitle ?? "" }
		func selected() -> String { editor().map { $0.rope.string(in: $0.selections.primary.range) } ?? "" }
		func text(_ name: String) -> String {
			let url = project.url.appendingPathComponent("src/" + name)
			return FileDocument.document(for: url)?.text.rope.string ?? (try? String(contentsOf: url, encoding: .utf8)) ?? ""
		}
		let use = project.url.appendingPathComponent("src/Use.php")
		app.open(use)
		wait(3) // the classes are read meanwhile
		click(editor(), on: "Hero()", after: 1, .command)
		check("⌘-click goes to the class", until(4) { front() == "Hero.php" }, front())
		key(kVK_ANSI_LeftBracket, .command)
		check("⌘[ goes back", until(2) { front() == "Use.php" }, front())
		click(editor(), on: "name()", after: 2)
		key("b", .command)
		check("⌘B goes to the method", until(4) { front() == "Hero.php" && self.line(editor()).contains("function name") }, front() + " " + line(editor()))
		key(kVK_ANSI_LeftBracket, .command)
		click(editor(), on: "hero->", after: 2, clicks: 2)
		check("a double click selects a word", selected().hasSuffix("hero"), selected())
		click(editor(), on: "return", after: 2, clicks: 3)
		check("a triple click selects the line", selected() == "\treturn $hero->name();\n", selected())
		click(editor(), on: "$hero = ")
		click(editor(), on: " = new", .shift)
		check("⇧-click selects up to it", selected() == "$hero", selected())
		click(editor(), on: "$hero = ")
		click(editor(), on: "return", .option)
		check("⌥-click adds a caret", editor()?.selections.all.count == 2)
		write("/")
		check("both write", text("Use.php").contains("/$hero = ") && text("Use.php").contains("/return"), text("Use.php"))
		key("z", .command)
		check("⌘Z takes both back", !text("Use.php").contains("/") && shell.current?.isEdited == false, text("Use.php"))
		key(kVK_Escape)
		if let editor = editor(), let from = place(of: "$hero = ", after: 0, in: editor), let to = place(of: " = new", after: 0, in: editor) {
			drag(from: from, to: to, in: window)
			check("dragging selects", selected() == "$hero", selected())
		}
		key("f", .command)
		write("hero")
		check("⌘F finds", until(2) { selected().lowercased() == "hero" }, selected())
		picture("find")
		key(kVK_Escape)
		check("Esc gives the keys back to the text", window.firstResponder === editor(), String(describing: window.firstResponder))
		key("l", .command)
		wait(0.5)
		write("3")
		key(kVK_Return)
		check("⌘L goes to a line", line(editor()).contains("function run"), line(editor()))
		dismiss()
		key("o", [.command, .shift])
		wait(0.6)
		write("Hero")
		_ = until(5) { self.front.map { self.rows(in: $0.contentView ?? NSView()).contains { $0.contains("Hero.php") } } == true }
		picture("quick", of: self.front)
		key(kVK_Return)
		check("⇧⌘O opens a file by its name", until(3) { front() == "Hero.php" }, front())
		click(editor(), on: "name()", after: 1)
		key(kVK_F7, .option)
		check("⌥F7 lists the usages", until(5) { self.rows(in: project.usages.view).contains { $0.contains("$hero->name()") } }, rows(in: project.usages.view))
		key(kVK_F6, .shift)
		check("⇧F6 asks for the name", until(5) { self.window.attachedSheet != nil })
		wait(0.8)
		write("title", replacing: true)
		wait(1)
		picture("rename", of: self.front)
		key(kVK_Return)
		check("and renames in both files", until(5) { text("Hero.php").contains("function title") && text("Use.php").contains("->title()") }, text("Use.php"))
		dismiss()
		key("z", .command)
		wait(1)
		if window.attachedSheet != nil { key(kVK_Return) }
		check("⌘Z takes the rename back in both", until(4) { text("Hero.php").contains("function name") && text("Use.php").contains("->name()") }, text("Use.php"))
		dismiss()
		app.open(use)
		click(editor(), on: "return")
		write("$hero->")
		wait(1.2)
		picture("completion")
		write("na")
		wait(0.6)
		key(kVK_Return)
		check("Return takes the completion", text("Use.php").contains("$hero->name()") && text("Use.php").components(separatedBy: "->name(").count == 3, text("Use.php"))
	}

	func database(_ project: Project) {
		func query(_ sql: String) -> String { run("/usr/bin/sqlite3", [project.url.appendingPathComponent("data.sqlite").path, sql]).trimmingCharacters(in: .whitespacesAndNewlines) }
		guard let doc = app.documents.last, let panel = doc.showInspector(section: 0) else { return check("the panel of databases", false) }
		wait(1)
		guard let picker = all(NSPopUpButton.self, in: panel).first, let (_, point) = target(picker) else { return }
		choose("Shop", at: point, in: window)
		guard let tree = all(NSOutlineView.self, in: panel).first else { return check("the tree", false) }
		func row(_ name: String, in table: NSTableView) -> NSView? {
			(0..<table.numberOfRows).first { self.text(table, $0).hasPrefix(name) }.flatMap { table.view(atColumn: 0, row: $0, makeIfNecessary: true) }
		}
		func arrow(_ name: String) -> NSView? {
			(0..<tree.numberOfRows).first { self.text(tree, $0).hasPrefix(name) }.flatMap { tree.rowView(atRow: $0, makeIfNecessary: true) }.flatMap { all(NSButton.self, in: $0).first }
		}
		check("choosing a connection lists its tables", until(5) { row("users", in: tree) != nil }, rows(in: panel))
		click(arrow("users"))
		wait(0.6)
		check("the arrow opens a table", tree.numberOfRows > 3, rows(in: panel))
		picture("tree")
		click(row("users", in: tree), clicks: 2)
		let view = project.query.view
		func grid() -> NSTableView? { all(NSTableView.self, in: view).first { $0.accessibilityLabel() == Strings.database.results } }
		check("a double click shows the data", until(5) { grid()?.numberOfRows == 2 }, grid()?.numberOfRows ?? -1)
		wait(0.5)
		picture("data")
		func cell(_ row: Int, _ column: Int) -> NSTextField? { grid()?.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTextField }
		func edit(_ row: Int, _ column: Int, _ text: String) {
			click(cell(row, column), clicks: 2)
			if cell(row, column)?.currentEditor() == nil, let field = cell(row, column) { window.makeFirstResponder(field) } // a text, see `click`
			write(text, replacing: true)
			key(kVK_Return)
		}
		func review() -> NSButton? { all(NSButton.self, in: view).first { !$0.isHidden && $0.title.hasPrefix(String(Strings.database.reviewChanges(count: 1).prefix(5))) } }
		edit(0, 1, "Eva")
		check("a cell takes what is written", cell(0, 1)?.stringValue == "Eva", cell(0, 1)?.stringValue ?? "")
		check("nothing is written to the database yet", query("SELECT name FROM users WHERE id = 1") == "Adam")
		click(review())
		check("the review asks", window.attachedSheet != nil)
		click(button(Strings.common.cancel))
		check("Cancel writes nothing", query("SELECT name FROM users WHERE id = 1") == "Adam")
		click(review())
		click(button(Strings.database.applyChanges))
		check("and the change is applied", until(4) { query("SELECT name FROM users WHERE id = 1") == "Eva" }, query("SELECT * FROM users"))
		check("the review is gone", until(3) { review() == nil })
		wait(0.5)
		choose(Strings.database.deleteRows, on: cell(1, 1))
		check("a deleted row waits for the review", review() != nil)
		choose(Strings.database.discardChanges, on: cell(1, 1))
		check("and can be let go", review() == nil && query("SELECT count(*) FROM users") == "2")
		choose(Strings.database.insertRow, on: cell(1, 1))
		check("a new row is in the grid", grid()?.numberOfRows == 3)
		edit(2, 1, "Ota")
		click(review())
		click(button(Strings.database.applyChanges))
		check("and then in the database", until(4) { query("SELECT count(*) FROM users WHERE name = 'Ota'") == "1" }, query("SELECT * FROM users"))
		choose(Strings.database.setNull, on: cell(0, 2))
		check("NULL from the menu", cell(0, 2)?.stringValue == "NULL", cell(0, 2)?.stringValue ?? "")
		choose(Strings.database.discardChanges, on: cell(0, 2))
		click(all(NSButton.self, in: panel).first { $0.accessibilityLabel() == Strings.database.newQuery || $0.toolTip == Strings.database.newQuery })
		wait(1)
		write("SELECT 7 AS seven")
		key(kVK_Return, .command)
		check("⌘Return runs a new query", until(4) { grid()?.numberOfRows == 1 && cell(0, 0)?.stringValue == "7" }, cell(0, 0)?.stringValue ?? "")
		picture("query")
		shell.current?.documents.first?.discardChanges()
		doc.compareMigrations(nil)
		guard until(5, { (project.comparisonWindow?.table.numberOfRows ?? 0) > 0 }), let comparison = project.comparisonWindow else { return check("the comparison", false) }
		wait(0.5)
		let list = comparison.table, content = comparison.window.contentView
		let names = comparison.rowsForSnapshot.map(\.text)
		click(names.firstIndex { $0.contains("orders.total") }.flatMap { list.view(atColumn: 0, row: $0, makeIfNecessary: true) })
		check("a click shows a difference", list.selectedRow == names.firstIndex { $0.contains("orders.total") })
		picture("comparison", of: comparison.window)
		click(content.flatMap { button(Strings.migrations.openMigration, in: $0) })
		check("the button opens the migration", until(3) { self.shell.current?.tabTitle == "002_orders.sql" && self.line(self.shell.current?.editor).contains("total") }, (shell.current?.tabTitle ?? "") + " " + line(shell.current?.editor))
		comparison.window.makeKeyAndOrderFront(nil)
		click(names.firstIndex { $0.contains("users.note") }.flatMap { list.view(atColumn: 0, row: $0, makeIfNecessary: true) }, clicks: 2)
		check("a double click shows what only the database has", until(4) { tree.selectedRow >= 0 && self.text(tree, tree.selectedRow).hasPrefix("note") }, tree.selectedRow >= 0 ? text(tree, tree.selectedRow) : "nothing")
	}

	func debug(_ project: Project) {
		let debugger = project.debugger, panel = DebugReader(check: self, project: project), view = panel.view
		let url = project.url.appendingPathComponent("main.js")
		func editor() -> EditorView? { shell.current?.editor }

		app.open(url)
		wait(1.5)
		click(gutterOf: "total = add", in: editor())
		check("a click on a number sets a breakpoint", editor()?.document.breakpoints.map(\.line) == [7], editor()?.document.breakpoints ?? [])
		key("d", .control)
		check("⌃D runs the file up to it", panel.stopped(at: "total = add", 20), panel.state() + panel.console())
		wait(0.5)
		picture("stopped")
		check("the frames and the variables are seen", (panel.list(Strings.debug.frames)?.enclosingScrollView?.frame.height ?? 0) > 60 && panel.names().contains("total"), panel.names())
		if let row = panel.names().firstIndex(of: "hero") {
			let arrow = panel.list(Strings.debug.variables)?.rowView(atRow: row, makeIfNecessary: true).flatMap { all(NSButton.self, in: $0).first }
			click(arrow)
			check("the arrow opens an object", until(3) { panel.value("level") == "3" }, panel.names())
		} else { check("the object is among the variables", false, panel.names()) }
		key(kVK_F7)
		check("F7 steps into the function", panel.stopped(at: "const sum"), panel.state())
		click(panel.list(Strings.debug.frames)?.view(atColumn: 0, row: 1, makeIfNecessary: true))
		check("a click on a frame shows its line", panel.stopped(at: "total = add") && debugger.selectedFrame == 1, panel.state())
		key(kVK_F8)
		check("F8 steps over", panel.stopped(at: "return sum"), panel.state())
		key(kVK_F8, .shift)
		check("⇧F8 steps out", until(10) { !debugger.frames.isEmpty && debugger.frames.first?.function != "add" && !debugger.variables.isEmpty }, panel.state())
		click(all(NSTextField.self, in: view).first { $0.accessibilityLabel() == Strings.debug.addWatch })
		write("total + 100")
		key(kVK_Return)
		check("a watch is evaluated", until(4) { panel.value("total + 100").hasPrefix("10") }, panel.names().map { $0 + "=" + panel.value($0) })
		click(panel.control(Strings.debug.resume))
		check("the button goes on to the next round", panel.stopped(at: "total = add") && panel.value("i") == "2", panel.state())
		if let row = panel.names().firstIndex(of: "total") {
			choose(Strings.debug.changeValue, on: panel.cell(row, 0))
			check("a value asks for the new one", window.attachedSheet != nil)
			picture("value", of: front)
			write("40", replacing: true)
			click(button(Strings.debug.changeValueButton))
			check("and takes it", until(4) { panel.value("total") == "40" }, panel.value("total"))
			check("the watch follows", until(4) { panel.value("total + 100") == "140" }, panel.value("total + 100"))
			dismiss()
		} else { check("the total is among the variables", false, panel.names()) }
		if let row = panel.names().firstIndex(of: "total + 100") {
			choose(Strings.debug.removeWatch, on: panel.cell(row, 0))
			check("a watch can be removed", debugger.watches.isEmpty, debugger.watches)
		}
		set(Strings.debug.condition, to: "i == 4", onGutterOf: "total = add", in: editor())
		check("the condition is kept", editor()?.document.breakpoints.first?.condition == "i == 4", editor()?.document.breakpoints ?? [])
		key("r", [.command, .option])
		check("⌥⌘R goes on to where the condition holds", panel.stopped(at: "total = add") && panel.value("i") == "4", panel.state())
		check("the program writes to the panel", panel.console().contains("total 42"), panel.console())
		set(Strings.debug.log, to: "round {i}", onGutterOf: "total = add", in: editor())
		check("the message is kept", editor()?.document.breakpoints.first?.log == "round {i}", editor()?.document.breakpoints ?? [])
		set(Strings.debug.condition, to: "i > 4", onGutterOf: "total = add", in: editor(), replacing: true)
		key("r", [.command, .option])
		check("it is written instead of a stop", until(6) { panel.console().contains("round 5") }, panel.console())
		check("the program runs on", until(4) { debugger.state == .running && panel.console().contains("waiting") }, panel.state() + panel.console())
		check("nothing can be stepped meanwhile", panel.control(Strings.debug.stepOver)?.isEnabled == false && editor()?.document.executionLine == nil)
		click(panel.control(Strings.debug.pause))
		check("the button pauses it", until(6) { if case .paused = debugger.state { true } else { false } }, panel.state())
		wait(0.5)
		picture("paused")
		key(kVK_F2, .command)
		check("⌘F2 ends it", until(4) { debugger.state == .idle }, panel.state())
		check("and leaves no mark", FileDocument.document(for: url)?.text.executionLine == nil)
		app.open(url)
		click(gutterOf: "total = add", in: editor())
		check("another click removes the breakpoint", editor()?.document.breakpoints.isEmpty == true, editor()?.document.breakpoints ?? [])
		app.open(project.url.appendingPathComponent("bad.js"))
		wait(1)
		key("d", .control)
		check("a program that fails says so", until(10) { debugger.state == .idle && panel.console().contains("wrong") }, panel.state() + panel.console())
		check("nothing is left of the one before", !panel.console().contains("round"), panel.console())
		guard !BrowserTarget.browsers().isEmpty else { return }
		command(Strings.debug.inBrowser)
		check("a page is asked for", until(2) { self.window.attachedSheet != nil })
		write("no page", replacing: true)
		click(button(Strings.debug.start))
		check("an address that is none is asked for again", until(3) { self.window.attachedSheet != nil } && debugger.state == .idle)
		wait(0.5)
		picture("browser", of: front)
		click(button(Strings.common.cancel))
		check("Cancel starts nothing", until(2) { self.window.attachedSheet == nil } && debugger.state == .idle)
	}

	/// PHP with Xdebug, which `Tools/clicks.sh` puts in the PATH.
	func php(_ project: Project) {
		let debugger = project.debugger, panel = DebugReader(check: self, project: project), view = panel.view
		let url = project.url.appendingPathComponent("main.php")
		func editor() -> EditorView? { shell.current?.editor }
		func ended() -> Bool { until(10) { debugger.state == .idle } }

		command(Strings.xdebug.menu)
		func setup() -> [String] { all(NSTableView.self, in: project.xdebug.view).first.map { table in (0..<table.numberOfRows).compactMap { table.view(atColumn: 0, row: $0, makeIfNecessary: true)?.accessibilityLabel() } } ?? [] }
		check("the setup is checked", until(10) { setup().count == 4 }, setup())
		func sees(_ row: Int) -> Bool { all(NSTableView.self, in: project.xdebug.view).first.map { $0.visibleRect.insetBy(dx: 0, dy: -1).contains($0.rect(ofRow: row)) } ?? false }
		check("all of it is seen in a low panel", until(2) { sees(0) && sees(3) }, "less")
		check("Xdebug is found", setup().contains { $0.contains("Xdebug 3") }, setup())
		click(button(Strings.xdebug.verify, in: project.xdebug.view))
		check("PHP gets through to the app", until(15) { setup().last?.hasPrefix(Strings.xdebug.connectionTitle) == true && setup().last?.contains(":") == true }, setup())
		check("and that is seen too", until(2) { sees(4) })
		picture("setup")

		app.open(url)
		wait(1.5)
		click(gutterOf: "$total = add", in: editor())
		key("d", .control)
		check("⌃D runs the file up to the breakpoint", panel.stopped(at: "$total = add", 20), panel.state() + panel.console())
		wait(0.5)
		picture("stopped")
		if let row = panel.names().firstIndex(of: "$hero") {
			click(panel.list(Strings.debug.variables)?.rowView(atRow: row, makeIfNecessary: true).flatMap { all(NSButton.self, in: $0).first })
			check("the arrow opens an object", until(3) { panel.value("level") == "3" }, panel.names())
		} else { check("the object is among the variables", false, panel.names()) }
		key(kVK_F7)
		check("F7 steps into the function", panel.stopped(at: "$sum = "), panel.state())
		click(panel.list(Strings.debug.frames)?.view(atColumn: 0, row: 1, makeIfNecessary: true))
		check("a click on a frame shows its line", panel.stopped(at: "$total = add") && debugger.selectedFrame == 1, panel.state())
		key(kVK_F8)
		check("F8 steps over", panel.stopped(at: "return $sum"), panel.state())
		key(kVK_F8, .shift)
		check("⇧F8 steps out", until(10) { !debugger.frames.isEmpty && debugger.frames.first?.function != "add" && !debugger.variables.isEmpty }, panel.state())
		click(all(NSTextField.self, in: view).first { $0.accessibilityLabel() == Strings.debug.addWatch })
		write("$total + 100")
		key(kVK_Return)
		check("a watch is evaluated", until(4) { panel.value("$total + 100").hasPrefix("10") }, panel.names().map { $0 + "=" + panel.value($0) })
		click(panel.control(Strings.debug.resume))
		check("the button goes on to the next round", panel.stopped(at: "$total = add") && until(3) { panel.value("$i") == "2" }, panel.state())
		if let row = panel.names().firstIndex(of: "$total") {
			choose(Strings.debug.changeValue, on: panel.cell(row, 0))
			write("40", replacing: true)
			click(button(Strings.debug.changeValueButton))
			check("a value can be changed", until(4) { panel.value("$total") == "40" }, panel.value("$total"))
			check("the watch follows", until(4) { panel.value("$total + 100") == "140" }, panel.value("$total + 100"))
			dismiss()
		} else { check("the total is among the variables", false, panel.names()) }
		check("Xdebug cannot pause, so the button is off", panel.control(Strings.debug.pause)?.isEnabled != true)
		set(Strings.debug.condition, to: "$i == 4", onGutterOf: "$total = add", in: editor())
		key("r", [.command, .option])
		check("⌥⌘R goes on to where the condition holds", panel.stopped(at: "$total = add") && until(3) { panel.value("$i") == "4" }, panel.state())
		set(Strings.debug.log, to: "round {$i}", onGutterOf: "$total = add", in: editor())
		set(Strings.debug.condition, to: "$i > 4", onGutterOf: "$total = add", in: editor(), replacing: true)
		key("r", [.command, .option])
		check("the program ends by itself", ended(), panel.state())
		check("the message is written instead of a stop", until(3) { panel.console().contains("\nmain.php:17  round 5\n") && panel.console().contains("round 6") }, panel.console())
		check("with what the program wrote, from the changed value on", panel.console().contains("total 42") && panel.console().contains("end"), panel.console())
		check("and leaves no mark", FileDocument.document(for: url)?.text.executionLine == nil)

		click(gutterOf: "$total = add", in: editor())
		check("another click removes the breakpoint", editor()?.document.breakpoints.isEmpty == true, editor()?.document.breakpoints ?? [])
		command(Strings.debug.stopOnExceptions)
		key("d", .control)
		check("a caught exception stops it", panel.stopped(at: "throw new"), panel.state())
		check("and is named", debugger.status.contains("caught"), debugger.status)
		picture("exception")
		key(kVK_F2, .command)
		check("⌘F2 ends it", until(4) { debugger.state == .idle }, panel.state())
		command(Strings.debug.stopOnExceptions)

		click(gutterOf: "return $sum", in: editor())
		command(Strings.debug.listen)
		check("the app listens", until(5) { debugger.isListening && debugger.state == .starting }, panel.state())
		let port = SettingsFile.load(SettingsFile.userURL)?.xdebugPort ?? 9003, script = Process()
		script.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MINORIDE_CLICKS_PHP"] ?? "")
		script.arguments = ["-dxdebug.mode=debug", "-dxdebug.start_with_request=yes", "-dxdebug.client_host=127.0.0.1", "-dxdebug.client_port=\(port)", url.path]
		script.standardOutput = FileHandle.nullDevice
		check("a program is started outside of the app", (try? script.run()) != nil)
		check("it stops here", panel.stopped(at: "return $sum"), panel.state())
		click(gutterOf: "return $sum", in: editor())
		key("r", [.command, .option])
		check("a breakpoint removed meanwhile does not stop it, and it ends", until(10) { !script.isRunning }, panel.state())
		check("the app waits for the next one", until(4) { debugger.isListening && debugger.state == .starting }, panel.state())
		command(Strings.debug.listen)
		check("the same command stops the listening", until(4) { !debugger.isListening && debugger.state == .idle }, panel.state())

		app.open(project.url.appendingPathComponent("bad.php"))
		wait(1)
		key("d", .control)
		check("a program that fails says so", ended() && until(3) { panel.console().contains("wrong") }, panel.state() + panel.console())
	}

	func tests(_ project: Project) {
		let panel = project.testResults, list = panel.outline
		func editor() -> EditorView? { shell.current?.editor }
		func front() -> String { shell.current?.tabTitle ?? "" }
		func found() -> [String] { (0..<list.numberOfRows).map { text(list, $0) } }
		func row(_ words: String) -> NSView? { found().firstIndex { $0.contains(words) }.flatMap { list.view(atColumn: 0, row: $0, makeIfNecessary: true) } }
		// A run may end before it is asked about.
		var started = 0, seen = 0, wasRunning = false
		panel.onOutcomeChange.append {
			let isRunning = panel.statusText.hasPrefix(Strings.testResults.running)
			if isRunning, !wasRunning { started += 1 }
			wasRunning = isRunning
		}
		func ends(_ passed: Bool) -> Bool {
			defer { seen = started }
			return until(40) { started > seen && panel.passed == passed }
		}
		func state() -> String { "\(panel.passed.map(String.init) ?? "running") \(panel.statusText) \(found())" }
		let code = project.url.appendingPathComponent("calc.go"), test = project.url.appendingPathComponent("calc_test.go")
		app.open(test)
		check("the tests are found", until(5) { editor()?.document.testPoints.count == 2 }, editor()?.document.testPoints.count ?? -1)
		choose(Strings.run.runNamed(name: "TestSub"), onGutterOf: "func TestSub", in: editor(), arrow: true)
		check("the arrow runs one test", ends(false), state())
		check("the panel shows only its failure", until(3) { list.window != nil && row("calc_test.go:13") != nil && (list.enclosingScrollView?.frame.height ?? 0) > 60 } && row("TestAdd") == nil, state())
		wait(0.5)
		picture("failed")
		app.open(code)
		wait(0.5)
		click(row("calc_test.go:13"))
		check("a click shows where it failed", until(3) { front() == "calc_test.go" && self.line(editor()).contains("t.Fatal") }, front() + " " + line(editor()))
		check("the list keeps the keys", until(1) { self.window.firstResponder === list }, String(describing: window.firstResponder))
		click(row("calc_test.go:13"), clicks: 2)
		wait(1) // the table opens it once more, some time after a click that is not from a real mouse
		check("a double click gives them to the text", window.firstResponder === editor(), String(describing: window.firstResponder))
		app.open(code)
		wait(0.5)
		click(editor(), on: "a + b // wrong", after: 2)
		key(kVK_ForwardDelete)
		write("-")
		key("u", .command)
		check("⌘U saves and runs all tests, they pass", ends(true), state())
		check("the text is what was tested", (try? String(contentsOf: code, encoding: .utf8))?.contains("a - b // wrong") == true)
		picture("passed")
		click(editor(), on: "a - b // wrong", after: 2)
		key(kVK_ForwardDelete)
		write("*")
		key("r", [.control, .option])
		check("⌃⌥R runs them again", ends(false), state())
		click(editor(), on: "a * b // wrong", after: 2)
		key(kVK_ForwardDelete)
		write("-")
		command(Strings.run.runFailed)
		check("only the failed ones run again", ends(true), state())
		app.open(test)
		wait(0.5)
		key("r", [.control, .shift])
		check("⌃⇧R runs the tests of the file", ends(true), state())
		command(Strings.coverage.run)
		check("the coverage is listed", ends(true) && until(3) { row("calc.go") != nil && list.window != nil }, state())
		wait(0.5)
		click(row("calc.go"))
		check("a click shows the first line no test ran", until(3) { front() == "calc.go" && self.line(editor()).contains("a > 100") || self.line(editor()).contains("return 0") }, front() + " " + line(editor()))
		check("the lines are marked", editor()?.document.coverage.isEmpty == false)
		picture("coverage")
		command(Strings.coverage.hide)
		check("and the marks can be hidden", editor()?.document.coverage.isEmpty == true && row("calc.go") == nil, state())
	}

	// MARK: Reading

	/// What the Debug section shows.
	@MainActor
	private struct DebugReader {
		let check: ClickCheck, project: Project
		/// The whole panel, the buttons stand next to the switch to Xdebug.
		var view: NSView { check.shell.bottomPanel ?? project.debugPanel.view }
		private var debugger: Debugger { project.debugger }
		private func editor() -> EditorView? { check.shell.current?.editor }

		func stopped(at words: String, _ seconds: Double = 10) -> Bool {
			check.until(seconds) {
				guard case .paused = debugger.state, !debugger.variables.isEmpty, let editor = editor(), let line = editor.document.executionLine else { return false }
				return editor.rope.string(in: editor.rope.lineRange(line)).contains(words)
			}
		}
		func state() -> String { "\(debugger.state) \(debugger.status) \(debugger.frames.map { "\($0.function):\($0.line)" }) \(debugger.variables.map { "\($0.name)=\($0.value)" })" }
		func list(_ label: String) -> NSTableView? { all(NSTableView.self, in: view).first { $0.accessibilityLabel() == label } }
		func names() -> [String] { list(Strings.debug.variables).map { table in (0..<table.numberOfRows).map { cell($0, 0)?.stringValue ?? "" } } ?? [] }
		func cell(_ row: Int, _ column: Int) -> NSTextField? { list(Strings.debug.variables)?.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTextField }
		func value(_ name: String) -> String { names().firstIndex(of: name).flatMap { cell($0, 1)?.stringValue } ?? "" }
		func control(_ title: String) -> NSButton? { all(NSButton.self, in: view).first { $0.toolTip == title } }
		func console() -> String { all(NSTextView.self, in: view).first { $0.accessibilityLabel() == Strings.debug.output }?.string ?? "" }
	}

	func line(_ editor: EditorView?) -> String {
		editor.map { $0.rope.string(in: $0.rope.lineRange($0.rope.line(containing: $0.selections.primary.head))) } ?? ""
	}

	func text(_ table: NSTableView, _ row: Int) -> String {
		table.view(atColumn: 0, row: row, makeIfNecessary: true).map { all(NSTextField.self, in: $0).map(\.stringValue).joined(separator: " ") } ?? ""
	}

	func rows(in view: NSView) -> [String] { all(NSTableView.self, in: view).first.map { table in (0..<table.numberOfRows).map { text(table, $0) } } ?? [] }

	var shell: WorkspaceWindow { (app.documents.last { $0.project != nil } ?? app.documents[0]).shell }
	var window: NSWindow { shell.window }

	func exists(_ project: Project, _ path: String) -> Bool { FileManager.default.fileExists(atPath: project.url.appendingPathComponent(path).path) }

	func output(_ project: Project, _ arguments: [String]) -> String {
		run("/usr/bin/git", ["--no-optional-locks", "-C", project.url.path] + arguments)
	}

	func run(_ program: String, _ arguments: [String]) -> String {
		let process = Process(), pipe = Pipe()
		process.executableURL = URL(fileURLWithPath: program)
		process.arguments = arguments
		process.standardOutput = pipe
		guard (try? process.run()) != nil else { return "" }
		return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
	}

	/// The button with that title, of the sheet when there is one.
	func button(_ title: String, in view: NSView? = nil) -> NSButton? {
		(view ?? window.attachedSheet?.contentView).flatMap { all(NSButton.self, in: $0).first { $0.title == title && !$0.isHiddenOrHasHiddenAncestor } }
	}

	func check(_ name: String, _ ok: Bool, _ found: Any = "") {
		if !ok {
			failures += 1
			picture("fail\(failures)", of: front)
		}
		print(ok ? "OK  " : "FAIL", name, ok ? "" : "– found: \(found)")
	}

	func picture(_ name: String, of window: NSWindow? = nil) {
		guard let content = (window ?? self.window).contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
		content.drawPicture(in: content.bounds, to: rep)
		try? rep.pngOnWindowBackground?.write(to: URL(fileURLWithPath: pictures.replacingOccurrences(of: ".png", with: "-\(name).png")))
	}

	// MARK: Hands

	/// The window a person would have in front.
	var front: NSWindow? {
		func takes(_ window: NSWindow) -> Bool { window.isVisible && window.canBecomeKey && (window as? NSPanel)?.becomesKeyOnlyIfNeeded != true }
		// The panel over a window is not among the ordered ones.
		let shown = NSApp.orderedWindows.first(where: takes).map { window in window.childWindows?.last(where: takes) ?? window }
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
		let takesFirst: @convention(block) (AnyObject, NSEvent?) -> Bool = { _, _ in true }
		answer(NSView.self, #selector(NSView.acceptsFirstMouse(for:)), takesFirst)
	}

	/// Lets the app handle its events, at most `seconds`, until `done`.
	func until(_ seconds: Double, _ done: () -> Bool) -> Bool {
		let end = Date().addingTimeInterval(seconds)
		while !done() {
			if Date() > end { return false }
			guard let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.02), inMode: .default, dequeue: true) else { continue }
			// The system gives keys to its own idea of the window in front, which here is none once another window was in front.
			if event.type == .keyDown || event.type == .keyUp, let sheet = front, sheet !== window && !event.modifierFlags.contains(.command) || event.modifierFlags.isDisjoint(with: [.command, .control, .option, .function]) {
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

	func wait(_ seconds: Double) { _ = until(seconds) { false } }

	/// Closes what a step has left open, so the next one is not blocked.
	func dismiss() {
		while let sheet = window.attachedSheet {
			window.endSheet(sheet, returnCode: .cancel)
			wait(0.5)
		}
	}

	func post(_ type: NSEvent.EventType, _ point: NSPoint, in window: NSWindow, _ modifiers: NSEvent.ModifierFlags = [], clicks: Int = 1) {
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
	func target(_ view: NSView?) -> (NSWindow, NSPoint)? {
		guard let view, let window = view.window, let frame = window.contentView?.superview else {
			check("a click has where to go", false, "no view")
			return nil
		}
		// A click right after the scrolling would go to what was there before.
		if view.scrollToVisible(view.bounds) { wait(0.3) }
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

	/// Clicks the text of an editor at the start of `words`, `after` letters further.
	func click(_ editor: EditorView?, on words: String, after: Int = 0, _ modifiers: NSEvent.ModifierFlags = [], clicks: Int = 1) {
		guard let editor, let point = place(of: words, after: after, in: editor), let window = editor.window else { return check("the text “\(words)” is there", false) }
		press(at: point, in: window, modifiers, clicks: clicks)
	}

	func place(of words: String, after: Int, in editor: EditorView) -> NSPoint? {
		let text = editor.rope.string
		guard let found = text.range(of: words) else { return nil }
		let offset = text.utf8.distance(from: text.startIndex, to: found.lowerBound) + after
		var point = editor.point(of: offset, line: editor.rope.line(containing: offset))
		point.x += 1
		point.y += editor.lineHeight / 2
		return editor.convert(point, to: nil)
	}

	func click(_ view: NSView?, _ modifiers: NSEvent.ModifierFlags = [], clicks: Int = 1) {
		guard let (window, point) = target(view) else { return }
		// Texts and the buttons of alerts take the mouse by gestures, which the system feeds only with what comes from a real one.
		if let text = view as? NSTextView { window.makeFirstResponder(text); return wait(0.2) }
		if let button = view as? NSButton, button.target is NSAlert { button.performClick(nil); return wait(0.5) }
		press(at: point, in: window, modifiers, clicks: clicks)
	}

	func press(at point: NSPoint, in window: NSWindow, _ modifiers: NSEvent.ModifierFlags = [], clicks: Int = 1) {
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

	func press(_ view: NSView?, _ down: NSEvent.EventType, _ up: NSEvent.EventType) {
		guard let (window, point) = target(view) else { return }
		post(down, point, in: window)
		post(up, point, in: window)
		wait(0.5)
	}

	func drag(_ view: NSView, to other: NSView, dx: CGFloat) {
		guard let (window, from) = target(view), let (_, to) = target(other) else { return }
		drag(from: from, to: NSPoint(x: to.x + dx, y: to.y), in: window)
	}

	func drag(from: NSPoint, to: NSPoint, in window: NSWindow) {
		post(.leftMouseDown, from, in: window)
		for step in 1...10 {
			let part = CGFloat(step) / 10
			post(.leftMouseDragged, NSPoint(x: from.x + (to.x - from.x) * part, y: from.y + (to.y - from.y) * part), in: window)
		}
		post(.leftMouseUp, to, in: window)
		wait(0.5)
	}

	/// The keys of the user's layout: the letter Z is elsewhere on a Czech one than on an American.
	lazy var codes: [String: Int] = (0..<50).reduce(into: [:]) { codes, code in
		if let letter = Self.letters(code, []) { codes[letter] = codes[letter] ?? code }
	}

	private static func event(_ code: Int, _ modifiers: NSEvent.ModifierFlags, isDown: Bool = true) -> NSEvent? {
		guard let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: isDown) else { return nil }
		event.flags = CGEventFlags(rawValue: UInt64(modifiers.rawValue))
		return NSEvent(cgEvent: event)
	}

	private static func letters(_ code: Int, _ modifiers: NSEvent.ModifierFlags) -> String? { event(code, modifiers)?.charactersIgnoringModifiers }

	/// A shortcut with a letter.
	func key(_ letter: String, _ modifiers: NSEvent.ModifierFlags) {
		if let code = codes[letter] { key(code, modifiers) } else { check("the layout has “\(letter)”", false) }
	}

	func key(_ code: Int, _ modifiers: NSEvent.ModifierFlags = []) {
		guard !modifiers.isEmpty else { return send(code, Self.letters(code, []) ?? "") }
		// As the keyboard sends it, the system finds the shortcut by the key itself.
		for isDown in [true, false] { Self.event(code, modifiers, isDown: isDown).map { NSApp.postEvent($0, atStart: false) } }
		wait(0.4)
	}

	func send(_ code: Int, _ characters: String, _ modifiers: NSEvent.ModifierFlags = []) {
		let window = front ?? window
		// A window that comes to the front gives its text to the keyboard, here nothing tells it that it did.
		if let view = window.firstResponder as? NSView, NSTextInputContext.current !== view.inputContext { view.inputContext?.activate() }
		for type in [NSEvent.EventType.keyDown, .keyUp] {
			let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
			                             windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
			                             isARepeat: false, keyCode: UInt16(code))
			if let event { NSApp.postEvent(event, atStart: false) }
		}
		wait(characters.count == 1 && modifiers.isEmpty ? 0.1 : 0.4)
	}

	/// Types into what has the keys.
	func write(_ text: String, replacing: Bool = false) {
		if replacing { key("a", .command) }
		for letter in text { send(letter == " " ? kVK_Space : kVK_ANSI_A, String(letter)) }
	}

	/// The number of the line with `words`, or the mark of its test.
	func gutter(at words: String, in editor: EditorView?, arrow: Bool = false) -> (NSWindow, NSPoint)? {
		guard let editor, let gutter = editor.gutter, let window = editor.window, let place = place(of: words, after: 0, in: editor) else {
			check("the line of “\(words)” is there", false)
			return nil
		}
		let y = gutter.convert(place, from: nil).y
		let point = gutter.convert(NSPoint(x: arrow ? EditorView.diagnosticDotX : gutter.bounds.width - 22, y: y), to: nil)
		let hit = window.contentView?.superview?.hitTest(point)
		check("the gutter takes the click", hit === gutter, String(describing: hit))
		return (window, point)
	}

	func click(gutterOf words: String, in editor: EditorView?) {
		if let (window, point) = gutter(at: words, in: editor) { press(at: point, in: window) }
	}

	func choose(_ title: String, onGutterOf words: String, in editor: EditorView?, arrow: Bool = false) {
		if let (window, point) = gutter(at: words, in: editor, arrow: arrow) { choose(title, at: point, in: window, with: arrow ? .leftMouseDown : .rightMouseDown) }
	}

	/// Chooses a command of the menu bar, which the app has only in front.
	func command(_ title: String) {
		func find(_ menu: NSMenu) -> (NSMenu, Int)? {
			menu.items.firstIndex { $0.title == title && $0.submenu == nil }.map { (menu, $0) } ?? menu.items.lazy.compactMap { $0.submenu.flatMap(find) }.first
		}
		guard let (menu, index) = NSApp.mainMenu.flatMap(find) else { return check("the menu has “\(title)”", false) }
		menu.update()
		check("“\(title)” applies", menu.items[index].isEnabled)
		menu.performActionForItem(at: index)
		wait(0.5)
	}

	/// The system closes a menu and a popover when another app opens a menu, and the scenes run at the same time: one of them at once.
	func alone(_ steps: () -> Void) {
		guard turn < 0 else { return steps() }
		turn = Darwin.open(URL(fileURLWithPath: pictures).deletingLastPathComponent().appendingPathComponent("../menu.lock").path, O_CREAT | O_RDWR, 0o600)
		flock(turn, LOCK_EX)
		steps()
		close(turn)
		turn = -1
	}

	/// Chooses the condition or the message of the breakpoint and writes it to the popover.
	func set(_ title: String, to text: String, onGutterOf words: String, in editor: EditorView?, replacing: Bool = false) {
		alone {
			choose(title, onGutterOf: words, in: editor)
			picture("breakpoint", of: front)
			write(text, replacing: replacing)
			key(kVK_Return)
		}
	}

	/// Opens the menu of `view` with the right button and chooses `title`.
	func choose(_ title: String, on view: NSView?, only opens: Bool = false) {
		guard let (window, point) = target(view) else { return }
		choose(title, at: point, in: window, with: .rightMouseDown, only: opens)
	}

	func choose(_ title: String, at point: NSPoint, in window: NSWindow, with press: NSEvent.EventType = .leftMouseDown, only opens: Bool = false) {
		alone { choose(title, at: point, in: window, press, only: opens) }
	}

	func choose(_ title: String, at point: NSPoint, in window: NSWindow, _ press: NSEvent.EventType, only opens: Bool) {
		func open() -> Bool {
			opened = nil
			chosen = nil
			wanted = opens ? nil : title
			post(press, point, in: window)
			// Without the release a menu of SwiftUI takes no other click.
			if press == .leftMouseDown {
				let up = Timer(timeInterval: 0.08, repeats: false) { _ in MainActor.assumeIsolated { self.post(.leftMouseUp, point, in: window) } }
				RunLoop.main.add(up, forMode: .common)
			}
			_ = until(press == .leftMouseDown ? 1.5 : 3) { self.opened != nil }
			return opened?.contains(title) == true && (opens || until(3) { self.chosen == title })
		}
		// Once more, a click of the user elsewhere closes it too, and the state of Git may come later.
		if !open(), chosen == nil {
			print("AGAIN", title, opened ?? ["no menu"])
			wait(press == .leftMouseDown ? 0.3 : 2)
			_ = open()
		}
		check("the menu has “\(title)”", opened?.contains(title) == true, opened ?? ["no menu"])
		if !opens { check("“\(title)” was chosen", chosen == title, chosen ?? "nothing") }
		wait(0.8)
	}

	@objc private func menuOpened(_ note: Notification) {
		guard let menu = note.object as? NSMenu, menu !== NSApp.mainMenu else { return }
		perform(#selector(answer(_:)), with: menu, afterDelay: 0.3, inModes: [.common, .eventTracking]) // filled only after this
	}

	@objc private func menuSent(_ note: Notification) { chosen = (note.userInfo?["MenuItem"] as? NSMenuItem)?.title }

	/// The arrow keys and Return, the menu itself then does what it would for a person.
	@objc private func answer(_ menu: NSMenu) {
		opened = menu.items.map(\.title)
		if !menu.items.contains(where: { !$0.isSeparatorItem && $0.isEnabled && $0.title == wanted }) { wanted = nil }
		steps = 0
		walk(menu)
	}

	/// The pointer of the user may lie over the menu and choose too, so each step looks where it is.
	@objc private func walk(_ menu: NSMenu) {
		steps += 1
		guard let wanted, steps < 60 else { return press(kVK_Escape, 27) }
		if menu.highlightedItem?.title == wanted { return press(kVK_Return, 13) }
		press(kVK_DownArrow, NSDownArrowFunctionKey)
		perform(#selector(walk(_:)), with: menu, afterDelay: 0.04, inModes: [.common, .eventTracking])
	}

	func press(_ code: Int, _ scalar: Int) {
		guard let letter = UnicodeScalar(scalar).map(String.init) else { return }
		let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: scalar > 0xF000 ? [.function, .numericPad] : [], timestamp: ProcessInfo.processInfo.systemUptime,
		                             windowNumber: 0, context: nil, characters: letter, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: UInt16(code))
		if let event { NSApp.postEvent(event, atStart: false) }
	}
}
#endif
