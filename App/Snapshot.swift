#if DEBUG
import AppKit
import MinorUpdater

// Debug builds only, for checking the UI from a script:
//        MinorIDE --dump-menu   prints the menu bar (add -AppleLanguages "(cs)" to check Czech)
//        MinorIDE --l10n-sample prints plural forms for several counts (same -AppleLanguages trick)
//        MinorIDE --snapshot <png> [file]   renders the editor to a PNG (visual check)
//        MINORIDE_FONT_SIZE=40 enlarges the font, useful with --snapshot
//        MINORIDE_FIND=<query> with --snapshot opens Find and Replace and saves the bar too
//        MINORIDE_FOLD=<line> with --snapshot folds the region headed by that line
//        MINORIDE_SCROLL=<line> with --snapshot scrolls that line to the top (pinned enclosing lines)
//        MINORIDE_SPLIT=right|down with --snapshot splits the editor and prints the pane frames
//        MINORIDE_HISTORY=1 with --snapshot shows Local History of the file (temporary versions)
//        MINORIDE_WELCOME=1 with --snapshot saves the welcome window and prints its frames
//        MINORIDE_SETTINGS=<tab> with --snapshot saves that Settings tab (0 General, 1 Editor, 2 Formatting, 3 Tools, 4 Updates)
//        MINORIDE_INSPECTOR=<0|1> with --snapshot <png> <folder> saves the right panel with a saved
//        database or server opened and its settings sheet, for a database also its diagram, with MINORIDE_FIND=<name> searched
//        MINORIDE_COMPARE=1 with MINORIDE_INSPECTOR=0 compares it with the migrations of the folder, prints the differences
//        and saves the window with one of each kind selected
//        MINORIDE_OPEN=<file>:<file> and MINORIDE_TABS=1 with MINORIDE_INSPECTOR open tabs, switch and
//        close the saved ones
//        MINORIDE_OPEN_CHECK=<file> with --snapshot <png> <folder> saves the window before, right after and a
//          second after a file opens in a new tab, and prints what moved
//        MINORIDE_GIT_PANEL=<changed file> with --snapshot <png> <repository> shows the Git section, clicks
//        a check box, types in the preview, opens the untracked group and the New Branch and Push To sheets and Remotes, saving
//        <png>-1.png to -7.png. With an unfinished merge it shows what Commit says and aborts the merge
//        MINORIDE_PULL=merge|rebase before it pulls a diverged branch and answers the question
//        MINORIDE_REMOTE=<ssh>:<file> with --snapshot <png> <folder> edits a file of a server through that ssh,
//        changes it there meanwhile, uploads over the comparison and saves the bar and the sheets. Also
//        prints what has the focus after a click on the Terminal section
//        MINORIDE_UPLOAD=<ssh>:<folder> with --snapshot <png> <repository> uploads its changed files to a folder of a
//        server through that ssh, and answers the question about files not uploaded when quitting
//        MINORIDE_XDEBUG=1|2 with --snapshot <png> <folder> saves the Xdebug section after its checks (2 also verifies)
//        MINORIDE_QUICKOPEN=<query> with --snapshot <png> <folder> prints Open Quickly's rows and frame
//        MINORIDE_QUICKOPEN_DARK=0|1 chooses its appearance
//        MINORIDE_QUICKOPEN_MODE=symbols|actions|everything uses Go to Symbol or Find Action instead
//        MINORIDE_PANEL=problems|composer|outline|hierarchy|calls|usages with --snapshot <png> <folder> and MINORIDE_OPEN shows
//        that section for the file
//        MINORIDE_RUN=1 with --snapshot <png> <folder> saves the sheet with the folder's run configurations, for each
//        of them, and runs the first one, =coverage runs the tests with coverage and saves the window,
//        =failed runs all tests, then the failed ones, =test the test at MINORIDE_CARET=<byte> of MINORIDE_OPEN
//        MINORIDE_SIDEBAR=1 with --snapshot <png> <folder> hides and shows the sidebar and prints where the toolbar
//        items are meanwhile
//        MINORIDE_CLICKS=1 with --snapshot <png> <repository> clicks the buttons that open a menu with the mouse and prints
//        which menu came and when, for the branch also with the panel hidden, while
//        files change and when Git fails, and saves the sheet with the progress of a command
//        MINORIDE_CLICKS=tabs|tree|git|conflict|stash|editor|database uses that part of the window with the mouse and keys, see
//        Tools/clicks.sh, which prepares the projects
//        MINORIDE_FIND_IN_PROJECT=<query> with --snapshot <png> <folder> prints Find in Project's results

extension NSBitmapImageRep {
	/// A drawn view has no background, that belongs to its window: without it dark text would be
	/// unreadable wherever the picture is shown on something dark.
	var pngOnWindowBackground: Data? {
		guard let canvas = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixelsWide, pixelsHigh: pixelsHigh, bitsPerSample: 8,
		                                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
		                                    bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
		canvas.size = size
		NSGraphicsContext.saveGraphicsState()
		defer { NSGraphicsContext.restoreGraphicsState() }
		NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: canvas)
		let area = NSRect(origin: .zero, size: size)
		NSApp.effectiveAppearance.performAsCurrentDrawingAppearance {
			NSColor.windowBackgroundColor.setFill()
			area.fill()
		}
		draw(in: area, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
		return canvas.representation(using: .png, properties: [:])
	}
}

extension NSView {
	/// `cacheDisplay` that shows selected rows the way a window does. Their background is a material that the system mixes with what
	/// is behind it, and drawn alone it comes out black.
	func drawPicture(in area: NSRect, to rep: NSBitmapImageRep) {
		let materials = all(NSTableRowView.self, in: self).filter(\.isSelected).flatMap { row in row.subviews.compactMap { $0 as? NSVisualEffectView } }.filter { !$0.isHidden }
		let frames = materials.map { convert($0.visibleRect, from: $0) }
		for material in materials { material.isHidden = true }
		defer { for material in materials { material.isHidden = false } }
		cacheDisplay(in: area, to: rep)
		guard !materials.isEmpty, let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
		NSGraphicsContext.saveGraphicsState()
		defer { NSGraphicsContext.restoreGraphicsState() }
		NSGraphicsContext.current = context
		// The text is drawn already and stays.
		context.compositingOperation = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .lighten : .darken
		effectiveAppearance.performAsCurrentDrawingAppearance {
			NSColor.unemphasizedSelectedContentBackgroundColor.setFill()
			for var frame in frames where !frame.isEmpty {
				frame.origin = NSPoint(x: frame.minX - area.minX, y: isFlipped ? area.maxY - frame.maxY : frame.minY - area.minY)
				NSBezierPath(roundedRect: frame, xRadius: 8, yRadius: 8).fill()
			}
		}
	}
}

/// Notes a menu that opens and closes it again.
private final class MenuWatch: NSObject {
	var last: (menu: NSMenu, at: Date)?
	var count = 0

	/// Where a picture of the next menu goes.
	var picture: String?

	@objc func opened(_ note: Notification) {
		guard let menu = note.object as? NSMenu else { return }
		last = (menu, Date())
		count += 1
		if picture != nil { perform(#selector(draw), with: nil, afterDelay: 0.2, inModes: [.common, .eventTracking]) }
		menu.perform(#selector(NSMenu.cancelTrackingWithoutAnimation), with: nil, afterDelay: 0.5, inModes: [.common, .eventTracking])
	}

	/// Only the system draws an open menu. A program may read its own windows without a permission.
	@objc private func draw() {
		defer { picture = nil }
		let mine = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? [])
			.filter { $0[kCGWindowOwnerPID as String] as? Int32 == getpid() && ($0[kCGWindowLayer as String] as? Int ?? 0) >= 100 }
		guard let picture, let id = mine.first?[kCGWindowNumber as String] as? UInt32 else { return print("no picture of the menu") }
		Self.save(id, to: picture)
	}

	/// What the system shows of a window of this program.
	static func save(_ window: UInt32, to path: String) {
		typealias Create = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
		guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage"),
		      let image = unsafeBitCast(symbol, to: Create.self)(.null, 8, window, 1)?.takeRetainedValue() else { return print("no picture of the window") }
		try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
	}
}

extension AppDelegate {

	/// Handles a utility argument and quits, false for a normal launch.
	func runUtility(_ args: ArraySlice<String>) -> Bool {
		if args.first == "--l10n-sample" { // prints plural forms of the loaded language
			print([0, 1, 2, 3, 4, 5, 11, 21, 22, 25, 101].map { Strings.format.spaceCount(count: $0) }.joined(separator: ", "))
			NSApp.terminate(nil)
			return true
		}
		if args.first == "--dump-menu" { // prints the menu bar (checks structure and localization)
			for item in NSApp.mainMenu?.items ?? [] {
				let sub = (item.submenu?.items ?? []).map { (entry: NSMenuItem) -> String in
					guard !entry.isSeparatorItem else { return "—" }
					var text = entry.title
					if !entry.keyEquivalent.isEmpty { text += " ⌘" + entry.keyEquivalent }
					if entry.isAlternate { text += " (alt)" }
					if entry.isHidden { text += " (hidden)" }
					return text
				}
				print("\(item.submenu?.title ?? item.title): \(sub.joined(separator: " | "))")
			}
			NSApp.terminate(nil)
			return true
		}
		if args.first == "--snapshot", args.count >= 2, ProcessInfo.processInfo.environment["MINORIDE_WELCOME"] != nil {
			showWelcome(nil)
			WelcomeWindow.shared.snapshot(to: args[args.startIndex + 1])
			NSApp.terminate(nil)
			return true
		}
		if args.first == "--snapshot", args.count >= 2, let tab = ProcessInfo.processInfo.environment["MINORIDE_SETTINGS"].flatMap(Int.init) {
			SettingsWindow.shared.snapshot(tab: tab, to: args[args.startIndex + 1])
			NSApp.terminate(nil)
			return true
		}
		if args.first == "--snapshot", args.count >= 2, let file = ProcessInfo.processInfo.environment["MINORIDE_GIT"] {
			snapshotGitWindows(of: URL(fileURLWithPath: file), to: args[args.startIndex + 1])
			NSApp.terminate(nil)
			return true
		}
		if args.first == "--snapshot", args.count >= 2 {
			EditorView.wrapsLines = ProcessInfo.processInfo.environment["MINORIDE_WRAP"] != nil
			let size = ProcessInfo.processInfo.environment["MINORIDE_FONT_SIZE"].flatMap(Double.init)
			// Not the user's settings, and the same on every display.
			EditorView.codeColors = ProcessInfo.processInfo.environment["MINORIDE_COLORS"].flatMap(CodeColors.init(rawValue:)) ?? .muted
			EditorView.editorFont = EditorView.font(family: nil, size: size.map { CGFloat($0) }, nonRetina: false)
			if let file = args.dropFirst(2).first {
				open(URL(fileURLWithPath: file))
			} else {
				openWindow(text: "snapshot", title: "snapshot")
			}
			if let file = ProcessInfo.processInfo.environment["MINORIDE_OPEN_CHECK"] {
				snapshotOpening(URL(fileURLWithPath: file), to: args[args.startIndex + 1])
			} else if let remote = ProcessInfo.processInfo.environment["MINORIDE_REMOTE"]?.split(separator: ":").map(String.init), remote.count == 2 {
				snapshotRemote(ssh: remote[0], file: remote[1], to: args[args.startIndex + 1])
			} else if let remote = ProcessInfo.processInfo.environment["MINORIDE_UPLOAD"]?.split(separator: ":").map(String.init), remote.count == 2 {
				snapshotUpload(ssh: remote[0], folder: remote[1], to: args[args.startIndex + 1])
			} else if let file = ProcessInfo.processInfo.environment["MINORIDE_GIT_PANEL"] {
				snapshotGitPanel(selecting: file, to: args[args.startIndex + 1])
			} else if ProcessInfo.processInfo.environment["MINORIDE_RUN"] == "coverage" {
				snapshotCoverage(to: args[args.startIndex + 1])
			} else if let mode = ProcessInfo.processInfo.environment["MINORIDE_RUN"], ["failed", "test", "profile"].contains(mode) {
				snapshotTests(mode, to: args[args.startIndex + 1])
			} else if ProcessInfo.processInfo.environment["MINORIDE_RUN"] != nil {
				snapshotRunConfigurations(to: args[args.startIndex + 1])
			} else if let scene = ProcessInfo.processInfo.environment["MINORIDE_CLICKS"], scene != "1" {
				ClickCheck(self, pictures: args[args.startIndex + 1]).run(scene)
			} else if ProcessInfo.processInfo.environment["MINORIDE_CLICKS"] != nil {
				snapshotClicks(to: args[args.startIndex + 1])
			} else if ProcessInfo.processInfo.environment["MINORIDE_SIDEBAR"] != nil {
				documents.last?.shell.checkSidebarButtons(to: args[args.startIndex + 1])
			} else if let section = ProcessInfo.processInfo.environment["MINORIDE_INSPECTOR"].flatMap(Int.init) {
				snapshotInspector(section: section, to: args[args.startIndex + 1])
			} else {
				snapshot(to: args[args.startIndex + 1])
			}
			print(documents.last?.window.title ?? "")
			NSApp.terminate(nil)
			return true
		}
		return false
	}

	/// The right panel with a database (0) or server (1) saved in the project, opened, and its
	/// settings sheet. The project is trusted only for this run.
	private func snapshotInspector(section: Int, to path: String) {
		guard var doc = documents.last, let project = doc.project, (try? project.setTrusted(true)) != nil else { return }
		defer { try? project.setTrusted(false) }
		// MINORIDE_OPEN=<file>:<file> opens them first, two or more make tabs.
		for file in ProcessInfo.processInfo.environment["MINORIDE_OPEN"]?.split(separator: ":") ?? [] {
			open(URL(fileURLWithPath: String(file)))
			doc = documents.last ?? doc
		}
		func wait(_ seconds: Double = 2) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
		func save(_ view: NSView?, _ name: String) {
			guard let view, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
			view.drawPicture(in: view.bounds, to: rep)
			try? rep.pngOnWindowBackground?
				.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-\(name).png")))
		}
		NSApp.appearance = NSAppearance(named: .aqua)
		doc.window.setContentSize(NSSize(width: 1300, height: 850))
		var database = DatabaseConnection()
		database.id = UUID(uuidString: "11111111-2222-3333-4444-555555555555") ?? database.id
		database.kind = .sqlite
		database.name = "Local data with a rather long connection name"
		database.file = project.url.appendingPathComponent("data.sqlite").path
		try? SQLiteSession.create(at: URL(fileURLWithPath: database.file))
		// MINORIDE_REDIS=<port or container> of a server without a password lists its keys instead, opens what is closed and shows the key at MINORIDE_ROW.
		let redis = ProcessInfo.processInfo.environment["MINORIDE_REDIS"]
		if let redis { (database.kind, database.port, database.container) = (.redis, Int(redis), Int(redis) == nil ? redis : nil) }
		try? Databases.store(.project(project.url)).save(database)
		var server = RemoteServer()
		server.id = database.id
		server.name = "Test server"
		server.host = "server.invalid"
		try? Servers.store(.project(project.url)).save(server)
		NotificationCenter.default.post(name: .databasesDidChange, object: nil)
		NotificationCenter.default.post(name: .serversDidChange, object: nil)
		// MINORIDE_TABS=1 switches to the first tab, edits it and closes the saved ones.
		if ProcessInfo.processInfo.environment["MINORIDE_TABS"] != nil, let first = doc.shell.tabs.first {
			let shell = doc.shell, strip = shell.tabStrip
			wait()
			let tab = strip.subviews.first { $0.menu != nil }
			_ = tab?.accessibilityPerformPress()
			wait()
			print("selected first", shell.current === first, "editor in the window", first.editor.window === shell.window, "focused", shell.window.firstResponder === first.editor)
			first.editor.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
			print("edited", first.isEdited, "window", shell.window.isDocumentEdited)
			doc.show()
			wait()
			print("edited later", first.isEdited, "tabs", shell.tabs.count)
			if let menu = tab?.menu {
				menu.delegate?.menuNeedsUpdate?(menu)
				print("menu", menu.items.map(\.title))
				menu.performActionForItem(at: menu.items.count - 1)
			}
			wait()
			print("left", documents.map(\.tabTitle), "edited", documents.map(\.isEdited))
			save(shell.window.contentView?.superview, "closed")
			first.document.discardChanges()
			return
		}
		guard let panel = doc.showInspector(section: section) else { return }
		wait()
		print("tabs", doc.shell.tabs.count, "window", NSStringFromRect(doc.window.frame), "content",
		      NSStringFromRect(doc.window.contentView?.frame ?? .zero))
		let frame = panel.convert(panel.bounds, to: nil)
		print("panel", NSStringFromRect(frame), "layout rect", NSStringFromRect(doc.window.contentLayoutRect),
		      "safe area top", panel.safeAreaInsets.top)
		if let popup = all(NSPopUpButton.self, in: panel).first {
			// What the last run chose is opened again.
			print("restored", popup.indexOfSelectedItem, popup.titleOfSelectedItem ?? "")
			popup.selectItem(at: 1)
			popup.sendAction(popup.action, to: popup.target)
			wait()
			if redis != nil, let outline = all(NSOutlineView.self, in: panel).first {
				for row in (0..<outline.numberOfRows).reversed() { outline.expandItem(outline.item(atRow: row)) }
				wait()
				for row in 0..<outline.numberOfRows {
					let text = (outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue ?? ""
					print(String(repeating: "  ", count: outline.level(forRow: row)) + "\(row) " + text)
				}
				outline.selectRowIndexes([ProcessInfo.processInfo.environment["MINORIDE_ROW"].flatMap(Int.init) ?? 0], byExtendingSelection: false)
				outline.sendAction(outline.doubleAction, to: outline.target)
				wait()
				save(doc.window.contentView?.superview, "keys")
			}
			save(doc.window.contentView?.superview, "open")
		}
		save(doc.window.contentView?.superview, "frame")
		if let popup = all(NSPopUpButton.self, in: panel).first {
			// What the last run chose is opened again.
			print("restored", popup.indexOfSelectedItem, popup.titleOfSelectedItem ?? "")
			popup.selectItem(at: 1)
			popup.sendAction(popup.action, to: popup.target)
			wait()
			save(doc.window.contentView?.superview, "open")
		}
		save(doc.window.contentView?.superview, "frame")
		if let frame = doc.window.contentView?.superview {
			for line in all(NSBox.self, in: frame) where line.identifier?.rawValue == "rightPanelDivider" {
				print("toolbar line", NSStringFromRect(line.convert(line.bounds, to: nil)))
			}
		}
		all(NSButton.self, in: panel).first { $0.identifier?.rawValue == "editSaved" }?.performClick(nil)
		wait()
		save(doc.window.attachedSheet?.contentView, "sheet")
		if let content = doc.window.attachedSheet?.contentView {
			all(NSButton.self, in: content).first { $0.title == Strings.database.testConnection }?.performClick(nil)
			wait()
			save(content, "tested")
		}
		if let sheet = doc.window.attachedSheet { doc.window.endSheet(sheet) }
		if section == 0, ProcessInfo.processInfo.environment["MINORIDE_COMPARE"] != nil {
			doc.compareMigrations(nil)
			wait()
			if let comparison = project.comparisonWindow {
				for (at, row) in comparison.rowsForSnapshot.enumerated() {
					print("  ", row.text)
					guard row.isFirst else { continue }
					comparison.table.selectRowIndexes([at], byExtendingSelection: false)
					wait(0.3)
					save(comparison.window.contentView?.superview, "compare\(at)")
				}
			}
			return
		}
		if section == 0, redis == nil {
			doc.showTableDiagram(nil)
			wait()
			if let diagram = project.diagramWindow {
				save(diagram.window.contentView?.superview, "diagram")
				if let word = ProcessInfo.processInfo.environment["MINORIDE_FIND"] {
					diagram.diagram.find(word)
					wait(0.5)
					save(diagram.window.contentView?.superview, "found")
				}
				try? diagram.diagram.pdf().write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-diagram.pdf")))
			}
		}
		doc.toggleRightPanel(nil)
		wait()
		save(doc.window.contentView?.superview, "hidden")
		doc.toggleRightPanel(nil)
	}

	/// Clicks buttons that open a menu. The click goes through the view under that point, as one with the mouse does.
	private func snapshotClicks(to path: String) {
		guard let doc = documents.last, let project = doc.project, (try? project.setTrusted(true)) != nil else { return }
		defer { try? project.setTrusted(false) }
		func wait(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
		let watch = MenuWatch()
		NotificationCenter.default.addObserver(watch, selector: #selector(MenuWatch.opened(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
		func click(_ button: NSView, _ name: String) {
			watch.last = nil
			guard let window = button.window, let frame = window.contentView?.superview else { return print("click:", name, "is not in a window") }
			let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
			let hit = frame.hitTest(frame.convert(point, from: nil))
			guard let hit, hit === button || hit.isDescendant(of: button) else { return print("click:", name, "is covered by", hit.map { String(describing: type(of: $0)) } ?? "nothing") }
			func event(_ type: NSEvent.EventType) -> NSEvent? {
				NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
				                   windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
			}
			guard let down = event(.leftMouseDown), let up = event(.leftMouseUp) else { return }
			let start = Date()
			NSApp.postEvent(down, atStart: false)
			NSApp.postEvent(up, atStart: false)
			let deadline = Date().addingTimeInterval(3)
			while watch.last == nil, Date() < deadline {
				if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.02), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
			}
			if let opened = watch.last {
				print("click:", name, "opened a menu of", opened.menu.numberOfItems, "(" + (opened.menu.items.first?.title ?? "") + ") in", Int(opened.at.timeIntervalSince(start) * 1000), "ms")
			} else {
				print("click:", name, "opened NOTHING")
			}
			wait(0.6)
		}
		wait(3)
		let branch = doc.shell.branchButton
		MenuWatch.save(UInt32(doc.window.windowNumber), to: path.replacingOccurrences(of: ".png", with: "-toolbar.png"))
		watch.picture = path
		click(branch, "branch, panel hidden")
		click(branch, "branch, panel shown")
		watch.count = 0
		for _ in 0..<2 { branch.performClick(nil) }
		wait(3)
		print("click: twice at once opened", watch.count, "menu")
		doc.shell.toggleBottomPanel()
		wait(1)
		click(branch, "branch, panel hidden again")
		doc.shell.show(section: PanelView.problemsSection)
		wait(1)
		click(branch, "branch, another section")
		// A build or a server that writes all the time.
		let file = project.url.appendingPathComponent("minoride-clicks.txt")
		let writes = Timer(timeInterval: 0.05, repeats: true) { _ in try? Data(UUID().uuidString.utf8).write(to: file) }
		RunLoop.main.add(writes, forMode: .common)
		wait(2)
		click(branch, "branch, files change")
		click(branch, "branch, files change")
		writes.invalidate()
		try? FileManager.default.removeItem(at: file)
		wait(2)
		// While a command runs, with its sheet, and when the status cannot be read.
		func save(_ name: String) {
			guard let sheet = doc.window.attachedSheet, let content = sheet.contentView else { return print("sheet:", name, "is not shown") }
			MenuWatch.save(UInt32(sheet.windowNumber), to: path.replacingOccurrences(of: ".png", with: "-\(name).png"))
			print("sheet:", name, all(NSTextField.self, in: content).map(\.stringValue))
		}
		project.git.perform(title: Strings.git.fetching, { git, _ -> Result<Void, GitFailure> in
			Thread.sleep(forTimeInterval: 1.5)
			git.onProgress?(.init(text: "Receiving objects: (420/1000), 1.20 MiB | 3.00 MiB/s", percent: 44))
			Thread.sleep(forTimeInterval: 4)
			return .success(())
		}, remote: CancelToken())
		wait(1)
		save("connecting")
		wait(1)
		save("progress")
		wait(5)
		print("sheet closed:", doc.window.attachedSheet == nil)
		let index = project.url.appendingPathComponent(".git/index"), aside = project.url.appendingPathComponent(".git/index.aside")
		try? FileManager.default.moveItem(at: index, to: aside)
		try? Data("broken".utf8).write(to: index)
		click(branch, "branch, the status fails")
		_ = try? FileManager.default.replaceItemAt(index, withItemAt: aside)
		wait(1)
		if let content = doc.window.contentView?.superview {
			for button in all(NSPopUpButton.self, in: content) where !button.isHiddenOrHasHiddenAncestor && button.isEnabled && button.window != nil && !button.visibleRect.isEmpty {
				click(button, "pop-up “\(button.title)” " + (button.accessibilityLabel() ?? ""))
			}
		}
	}

	/// Drives the Git section as a user would. The repository is trusted only for this run.
	/// The new tab must look like the last one from its first frame: same toolbar, tree and panels.
	/// MINORIDE_OPEN=<file>:<file> opens tabs first.
	private func snapshotOpening(_ file: URL, to path: String) {
		guard let project = documents.last?.project, (try? project.setTrusted(true)) != nil else { return }
		defer { try? project.setTrusted(false) }
		func wait(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
		func save(_ name: String) {
			guard let doc = documents.last, let frame = doc.window.contentView?.superview else { return }
			if let outline = doc.shell.sidebar?.outline, let tree = doc.shell.sidebar {
				print(name, "tree", NSStringFromRect(tree.convert(tree.bounds, to: nil)), "scroll", NSStringFromPoint(tree.contentView.bounds.origin),
				      "rows", outline.numberOfRows, "selected", outline.selectedRow)
			}
			let branch = doc.shell.branchButton
			print(name, "window", NSStringFromRect(doc.window.frame), "branch", NSStringFromRect(branch.convert(branch.bounds, to: nil)),
			      "toolbar", doc.window.toolbar?.visibleItems?.count ?? 0)
			guard let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
			frame.drawPicture(in: frame.bounds, to: rep)
			try? rep.pngOnWindowBackground?
				.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-\(name).png")))
		}
		NSApp.appearance = NSAppearance(named: .aqua)
		documents.last?.window.setContentSize(NSSize(width: 1300, height: 850))
		for file in ProcessInfo.processInfo.environment["MINORIDE_OPEN"]?.split(separator: ":") ?? [] { open(URL(fileURLWithPath: String(file))) }
		wait(2)
		if let tree = documents.last?.shell.sidebar { // the user scrolled the tree
			tree.contentView.scroll(to: NSPoint(x: 0, y: 150))
			tree.reflectScrolledClipView(tree.contentView)
		}
		wait(1)
		save("before")
		let start = Date()
		open(file)
		print("opened in", Int(Date().timeIntervalSince(start) * 1000), "ms")
		save("first")
		wait(1)
		save("settled")
		documents.last?.window.setContentSize(NSSize(width: 1000, height: 700))
		// The caret next to a bracket shows the pair.
		if let editor = documents.last?.editor, let brace = editor.rope.bytes(in: 0..<editor.rope.byteCount).firstIndex(of: 0x7B) { editor.moveCaret(to: brace) }
		wait(1)
		save("narrow")
	}

	private func snapshotCoverage(to path: String) {
		guard let doc = documents.last, let project = doc.project, (try? project.setTrusted(true)) != nil else { return }
		defer { try? project.setTrusted(false) }
		NSApp.appearance = NSAppearance(named: .aqua)
		doc.window.setContentSize(NSSize(width: 1200, height: 760))
		// MINORIDE_OPEN=<file> is the one whose marks are shown.
		if let file = ProcessInfo.processInfo.environment["MINORIDE_OPEN"] { open(URL(fileURLWithPath: file), from: project) }
		doc.runTestsWithCoverage(nil)
		let deadline = Date().addingTimeInterval(45)
		var hasAnswered = false
		while !project.testResults.hasCoverage && Date() < deadline {
			RunLoop.main.run(until: Date().addingTimeInterval(0.1))
			// A package is missing. MINORIDE_ACTION=install agrees.
			guard !hasAnswered, let sheet = doc.window.attachedSheet, let content = sheet.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { continue }
			hasAnswered = true
			content.drawPicture(in: content.bounds, to: rep)
			try? rep.pngOnWindowBackground?.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-sheet.png")))
			guard ProcessInfo.processInfo.environment["MINORIDE_ACTION"] == "install" else { break }
			doc.window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
		}
		RunLoop.main.run(until: Date().addingTimeInterval(1))
		let shown = documents.first { $0.project === project && $0.window.delegate === $0 } ?? doc
		print("coverage:", project.testResults.statusText, shown.document.text.coverage.sorted { $0.key < $1.key }.map { "\($0.key + 1)\($0.value ? "+" : "-")" })
		guard let content = doc.window.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
		content.drawPicture(in: content.bounds, to: rep)
		try? rep.pngOnWindowBackground?.write(to: URL(fileURLWithPath: path))
	}

	private func snapshotTests(_ mode: String, to path: String) {
		guard let doc = documents.last, let project = doc.project, (try? project.setTrusted(true)) != nil else { return }
		defer { try? project.setTrusted(false) }
		NSApp.appearance = NSAppearance(named: .aqua)
		doc.window.setContentSize(NSSize(width: 1200, height: 760))
		let environment = ProcessInfo.processInfo.environment
		if let file = environment["MINORIDE_OPEN"] { open(URL(fileURLWithPath: file), from: project) }
		RunLoop.main.run(until: Date().addingTimeInterval(1))
		let shown = documents.first { $0.project === project && $0.window.delegate === $0 } ?? doc
		if let caret = environment["MINORIDE_CARET"].flatMap(Int.init) { shown.focusedPane.editor.reveal(caret..<caret) }
		print("tests:", shown.document.text.testPoints.map { "\($0.line + 1) \($0.name)" })
		func run(_ start: () -> Void) {
			start()
			RunLoop.main.run(until: Date().addingTimeInterval(1))
			let deadline = Date().addingTimeInterval(project.lastRun == nil ? 4 : 40)
			while project.testResults.passed == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
			print("result:", project.testResults.statusText)
		}
		if mode == "profile" {
			shown.profileFile(nil)
			let deadline = Date().addingTimeInterval(30)
			var found: NSWindow?
			while found == nil, Date() < deadline {
				RunLoop.main.run(until: Date().addingTimeInterval(0.2))
				found = NSApp.windows.first { $0.title == Strings.profile.title }
			}
			RunLoop.main.run(until: Date().addingTimeInterval(1))
			if let content = found?.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
				content.drawPicture(in: content.bounds, to: rep)
				try? rep.pngOnWindowBackground?.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-page.png")))
			}
		} else if mode == "test" { run { shown.runTestAtCursor(nil) } } else {
			run { shown.runTests(nil) }
			run { shown.runFailedTests(nil) }
		}
		RunLoop.main.run(until: Date().addingTimeInterval(1))
		guard let content = doc.window.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
		content.drawPicture(in: content.bounds, to: rep)
		try? rep.pngOnWindowBackground?.write(to: URL(fileURLWithPath: path))
	}

	private func snapshotRunConfigurations(to path: String) {
		guard let doc = documents.last, let project = doc.project, (try? project.setTrusted(true)) != nil else { return }
		defer { try? project.setTrusted(false) }
		NSApp.appearance = NSAppearance(named: .aqua)
		let sheet = RunConfigurationsSheet(project: project, file: doc.document.url) { _, _ in }
		sheet.present(on: doc.window)
		for row in 0..<max(sheet.drafts.count, 1) {
			sheet.select(sheet.drafts.isEmpty ? nil : row)
			RunLoop.main.run(until: Date().addingTimeInterval(0.5))
			guard let content = sheet.panel.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
			content.drawPicture(in: content.bounds, to: rep)
			try? rep.pngOnWindowBackground?
				.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-\(row).png")))
		}
		doc.window.endSheet(sheet.panel)
		if let first = RunConfigurations.load(project).first { doc.run(first) }
		RunLoop.main.run(until: Date().addingTimeInterval(8))
	}

	private func snapshotGitPanel(selecting file: String, to path: String) {
		guard let doc = documents.last, let project = doc.project, (try? project.setTrusted(true)) != nil else { return }
		defer { try? project.setTrusted(false) }
		func wait(_ seconds: Double = 2) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
		// As in `snapshotGitWindows`: dark text on nothing stays readable.
		NSApp.appearance = NSAppearance(named: .aqua)
		doc.window.setContentSize(NSSize(width: 1300, height: 850))
		doc.showGitChanges(nil)
		wait(4)
		let panel = project.git.view
		guard let outline = all(NSOutlineView.self, in: panel).first else { return print("no list") }
		func rows() -> [String] {
			(0..<outline.numberOfRows).compactMap { row in
				(outline.item(atRow: row) as? GitNode).map { node in
					"\(node.name) \(node.change.map { "\($0.kind) \($0.staging)" } ?? "group or folder")"
				}
			}
		}
		func checks() -> [NSButton] {
			all(CommitDiffView.self, in: panel).first.map { all(NSButton.self, in: $0).filter { !($0 is NSPopUpButton) && !$0.isHidden && $0.superview?.isFlipped == true } } ?? []
		}
		func save(_ step: Int) {
			print("step", step, rows(), "boxes", checks().map(\.state.rawValue))
			guard let content = doc.window.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
			content.drawPicture(in: content.bounds, to: rep)
			try? rep.pngOnWindowBackground?
				.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-\(step).png")))
		}
		if let answer = ProcessInfo.processInfo.environment["MINORIDE_PULL"] {
			project.git.pull(nil)
			wait(4)
			guard let sheet = doc.window.attachedSheet, let content = sheet.contentView,
			      let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return print("no pull sheet") }
			print("sheet", all(NSTextField.self, in: content).map(\.stringValue), all(NSButton.self, in: content).map(\.title))
			content.drawPicture(in: content.bounds, to: rep)
			try? rep.pngOnWindowBackground?
				.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-0.png")))
			doc.window.endSheet(sheet, returnCode: answer == "merge" ? .alertFirstButtonReturn : .alertSecondButtonReturn)
			wait(4)
			if let failure = doc.window.attachedSheet { doc.window.endSheet(failure, returnCode: .cancel) }
			return save(1)
		}
		let row = (0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? GitNode)?.change?.path == file }
		guard let row else { return print("not changed", rows()) }
		outline.selectRowIndexes([row], byExtendingSelection: false)
		wait(4)
		save(1)
		if !project.git.conflictBar.isHidden { // what Commit says about the conflict, then what is left after giving up
			print("bar", project.git.conflictBar.label.stringValue)
			all(NSButton.self, in: panel).first { $0.title == Strings.git.commit }?.performClick(nil)
			for step in [2, 3] {
				wait()
				guard let sheet = doc.window.attachedSheet, let content = sheet.contentView,
				      let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return print("no sheet") }
				print("sheet", all(NSTextField.self, in: content).map(\.stringValue), all(NSButton.self, in: content).map(\.title))
				content.drawPicture(in: content.bounds, to: rep)
				try? rep.pngOnWindowBackground?
					.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-\(step).png")))
				doc.window.endSheet(sheet, returnCode: step == 2 ? .alertThirdButtonReturn : .alertFirstButtonReturn)
			}
			wait(4)
			return save(4)
		}
		checks().first?.performClick(nil)
		wait(4)
		save(2)
		for _ in 0..<2 { // one line, then the next one
			checks().first { $0.controlSize == .mini && $0.state == .on }?.performClick(nil)
			wait(2)
		}
		save(9)
		// The right editor is the second one of the preview.
		if let preview = all(CommitDiffView.self, in: panel).first, let editor = all(EditorView.self, in: preview).last {
			doc.window.makeFirstResponder(editor)
			editor.setSelections(SelectionSet(caret: 0))
			editor.insertText("// typed in the preview\n", replacementRange: NSRange(location: NSNotFound, length: 0))
			wait(4)
			save(3)
		}
		if let group = (0..<outline.numberOfRows).compactMap({ outline.item(atRow: $0) as? GitNode }).first(where: { $0.path == GitNode.unversioned }) {
			outline.expandItem(group)
			wait()
			outline.scrollRowToVisible(outline.numberOfRows - 1)
			save(4)
		}
		for item in all(NSPopUpButton.self, in: panel).compactMap(\.menu).flatMap(\.items) {
			print("branch menu", item.title, item.state == .on ? "(current)" : "", item.submenu?.items.map { $0.isEnabled ? $0.title : "-" + $0.title } ?? [])
		}
		// The New Branch sheet, with text pasted into its field.
		project.git.newBranch(nil)
		wait()
		guard let sheet = doc.window.attachedSheet, let content = sheet.contentView,
		      let field = all(NSTextField.self, in: content).first(where: \.isEditable) else { return print("no sheet") }
		sheet.makeFirstResponder(field)
		(field.currentEditor() as? NSTextView)?.insertText("Oprava (žlutý kůň) _ [2] with a long name that does not fit into the field of the sheet and has to scroll sideways", replacementRange: NSRange(location: NSNotFound, length: 0))
		wait()
		print("branch field", field.stringValue, "buttons", all(NSButton.self, in: content).map(\.title))
		if let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
			content.drawPicture(in: content.bounds, to: rep)
			try? rep.pngOnWindowBackground?
				.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-5.png")))
		}
		doc.window.endSheet(sheet, returnCode: .cancel)
		wait()
		project.git.pushTo(nil)
		wait()
		guard let push = doc.window.attachedSheet, let content = push.contentView,
		      let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return print("no push sheet") }
		content.drawPicture(in: content.bounds, to: rep)
		try? rep.pngOnWindowBackground?
			.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-6.png")))
		doc.window.endSheet(push, returnCode: .cancel)
		wait()
		project.git.showRemotes(nil)
		wait()
		guard let remotes = project.git.remotesWindow?.window.contentView,
		      let list = remotes.bitmapImageRepForCachingDisplay(in: remotes.bounds) else { return print("no remotes") }
		remotes.drawPicture(in: remotes.bounds, to: list)
		try? list.pngOnWindowBackground?
			.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-7.png")))
	}

	/// The file is on this Mac, so the check can change it behind the back of the editor.
	private func snapshotRemote(ssh: String, file: String, to path: String) {
		guard let project = documents.last?.project, (try? project.setTrusted(true)) != nil else { return }
		defer { try? project.setTrusted(false) }
		func wait(_ seconds: Double = 2) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
		let url = URL(fileURLWithPath: file)
		func onServer() -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "missing" }
		func change(_ old: String, _ new: String) { try? onServer().replacingOccurrences(of: old, with: new).write(to: url, atomically: false, encoding: .utf8) }
		func type(_ old: String, _ new: String) {
			guard let doc = documents.last else { return }
			let text = doc.document.text.rope.string
			guard let range = text.range(of: old) else { return print("no", old) }
			let start = text.utf8.distance(from: text.startIndex, to: range.lowerBound)
			doc.editor.replace([(start..<start + old.utf8.count, new)])
		}
		func save(_ step: String) {
			guard let doc = documents.last else { return }
			let sheet = doc.window.attachedSheet
			guard let content = (sheet ?? doc.window).contentView else { return }
			print("==", step, "|", doc.window.title, "| sheet", sheet != nil, "|", all(NSTextField.self, in: content).map(\.stringValue).filter { !$0.isEmpty }.suffix(12))
			let bar = doc.panes.last?.remoteBar
			print("bar", bar.map { all(NSTextField.self, in: $0).map(\.stringValue) } ?? [], "server:", onServer().debugDescription)
			guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
			content.appearance = NSAppearance(named: .aqua)
			content.drawPicture(in: content.bounds, to: rep)
			try? rep.pngOnWindowBackground?
				.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-\(step).png")))
		}
		func press(_ title: String) {
			guard let content = documents.last?.window.attachedSheet?.contentView,
			      let button = all(NSButton.self, in: content).first(where: { $0.title == title }) else { return print("no button", title) }
			button.performClick(nil)
		}
		NSApp.appearance = NSAppearance(named: .aqua)
		documents.last?.window.setContentSize(NSSize(width: 1300, height: 800))
		documents.last?.shell.checkTerminalFocus()
		// Every item of View › Panels shows its section.
		@MainActor func items(_ menu: NSMenu) -> [NSMenuItem] { menu.items.flatMap { [$0] + ($0.submenu.map(items) ?? []) } }
		for item in items(NSApp.mainMenu ?? NSMenu()) where [#selector(DocumentWindow.showBottomSection(_:)), #selector(DocumentWindow.showRightSection(_:))].contains(item.action) {
			guard let doc = documents.last, doc.validateMenuItem(item) else { return print("disabled", item.title) }
			_ = doc.perform(item.action, with: item)
			wait(0.3)
			print("panel", item.title, doc.shell.shownSections, doc.window.firstResponder.map { String(describing: Swift.type(of: $0)) } ?? "none")
		}
		ServerConnector.ssh = ssh
		let server = RemoteServer(name: "Test server", host: "127.0.0.1")
		try? Servers.store(.project(project.url)).save(server)
		guard let window = documents.last?.window else { return }
		project.remoteFiles.edit(file, on: server, over: window)
		wait(5)
		save("opened")
		type("two", "two of mine")
		wait(1)
		save("edited")
		change("nine", "nine of the server")
		documents.last?.uploadToServer(nil)
		wait(3)
		save("changed")
		change("five", "five of the server")
		if let content = documents.last?.window.attachedSheet?.contentView, let text = all(BandTextView.self, in: content).first(where: \.isEditable) {
			documents.last?.window.attachedSheet?.makeFirstResponder(text)
			text.setSelectedRange(NSRange(location: 0, length: 0))
			text.insertText("typed in the comparison\n", replacementRange: NSRange(location: NSNotFound, length: 0))
			wait(1)
			text.undo(nil)
			print("undone", text.realLines().first?.text ?? "")
			text.redo(nil)
			print("redone", text.realLines().first?.text ?? "")
		}
		press(Strings.server.upload)
		wait(3)
		save("again")
		press(Strings.server.upload)
		wait(3)
		save("uploaded")
		type("one", "one, later")
		wait(1)
		documents.last?.window.performClose(nil)
		wait(1)
		save("closing")
		let copy = documents.last?.document.url
		press(Strings.server.upload)
		wait(3)
		print("closed", documents.last?.document.url != copy, "copy left", copy.map { FileManager.default.fileExists(atPath: $0.path) } ?? false, onServer().debugDescription)
	}

	/// Git › Upload Changed Files… and the question when quitting. The project is trusted only for this run.
	private func snapshotUpload(ssh: String, folder: String, to path: String) {
		guard let doc = documents.last, let project = doc.project, (try? project.setTrusted(true)) != nil else { return }
		defer { try? project.setTrusted(false) }
		func wait(_ seconds: Double = 2) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
		var history: NSWindow?
		/// The front sheet, also one over a sheet.
		func sheet() -> NSWindow? {
			var top = (history ?? documents.last?.window)?.attachedSheet
			while let next = top?.attachedSheet { top = next }
			return top
		}
		func save(_ step: String) {
			print("==", step)
			guard let content = sheet()?.contentView else { return print("no sheet") }
			if let table = all(NSTableView.self, in: content).first, table.numberOfColumns == 2 {
				for row in 0..<table.numberOfRows {
					let box = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSButton
					let state = (table.view(atColumn: 1, row: row, makeIfNecessary: true) as? NSTableCellView)?.textField
					print(box?.state == .on ? "[x]" : box?.isEnabled == true ? "[ ]" : " - ", box?.title ?? "", "|", state?.stringValue ?? "")
				}
			} else {
				print(all(NSTextField.self, in: content).map(\.stringValue).filter { !$0.isEmpty })
			}
			print("buttons", all(NSButton.self, in: content).filter { $0.isEnabled && !$0.title.isEmpty && $0.superview is NSStackView }.map(\.title))
			content.appearance = NSAppearance(named: .aqua)
			guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
			content.drawPicture(in: content.bounds, to: rep)
			try? rep.pngOnWindowBackground?
				.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-\(step).png")))
		}
		func press(_ title: String) {
			guard let content = sheet()?.contentView,
			      let button = all(NSButton.self, in: content).first(where: { $0.title.hasPrefix(title) && $0.isEnabled }) else { return print("no button", title) }
			button.performClick(nil)
		}
		NSApp.appearance = NSAppearance(named: .aqua)
		doc.window.setContentSize(NSSize(width: 1300, height: 800))
		ServerConnector.ssh = ssh
		let server = RemoteServer(name: "Test server", host: "127.0.0.1", remotePath: folder)
		try? Servers.store(.project(project.url)).save(server)
		wait()
		doc.gitUploadChanges(nil)
		wait(6)
		save("checked")
		press(Strings.server.upload)
		wait(4)
		save("uploaded")
		if let content = sheet()?.contentView, let table = all(NSTableView.self, in: content).first {
			for row in 0..<table.numberOfRows {
				guard let state = (table.view(atColumn: 1, row: row, makeIfNecessary: true) as? NSTableCellView)?.textField, state.stringValue == Strings.server.stateDiffers else { continue }
				table.selectRowIndexes([row], byExtendingSelection: false)
				press(Strings.compare.compare)
				wait(3)
				save("compared")
				press(Strings.server.upload)
				wait(3)
				save("replaced")
				break
			}
		}
		press(Strings.menu.close)
		wait(1)
		// The files of the last commit, from the history of the repository.
		open(project.url.appendingPathComponent("src/safe.txt"))
		documents.last?.showRepositoryHistory(nil)
		wait(3)
		history = NSApp.windows.first { $0.delegate is GitHistoryWindow }
		if let content = history?.contentView { all(NSButton.self, in: content).first { $0.title.hasPrefix(Strings.server.uploadCommit) }?.performClick(nil) }
		wait(5)
		save("commit")
		press(Strings.menu.close)
		history?.close()
		history = nil
		project.remoteFiles.edit(folder + "/quit.txt", on: server, over: doc.window)
		wait(4)
		guard let opened = documents.last, let url = opened.document.url else { return }
		opened.editor.insertText("mine ", replacementRange: NSRange(location: NSNotFound, length: 0))
		print("saved", opened.write(opened.document, to: url))
		confirmUploads { print("may quit", $0) }
		wait(1)
		save("quit")
		press(Strings.server.uploadAndQuit)
		wait(3)
		confirmUploads { print("may quit without a question", $0) }
	}

	/// MINORIDE_GIT=<changed file at the root of a repository> opens Repository History, Interactive
	/// Rebase (of three commits and of the whole history), Cherry-Pick (from its other branches), Stashes,
	/// History of the file and Blame of its first commit and saves them as <png>-log.png, -rebase.png,
	/// -whole.png, -pick.png, -stash.png, -file.png and -blame.png.
	private func snapshotGitWindows(of file: URL, to path: String) {
		// Controls drawn into a bitmap have no window behind them, dark text on nothing stays readable.
		NSApp.appearance = NSAppearance(named: .aqua)
		let root = file.deletingLastPathComponent()
		let history = GitHistoryWindow(file: file, wholeRepository: true)
		let rebase = RebaseWindow(root: root, branch: "main", upstream: nil, count: 3)
		let whole = RebaseWindow(root: root, branch: "main", upstream: nil, count: 100)
		let fileHistory = GitHistoryWindow(file: file)
		let heads = (try? FileManager.default.contentsOfDirectory(atPath: root.path + "/.git/refs/heads")) ?? []
		let picker = CherryPickWindow(root: root, current: "main", branches: heads.filter { $0 != "main" }.sorted())
		let stashes = StashWindow(root: root)
		RunLoop.main.run(until: Date().addingTimeInterval(8))
		fileHistory.table.selectRowIndexes([fileHistory.commits.count - 1], byExtendingSelection: false)
		fileHistory.showBlame(nil)
		RunLoop.main.run(until: Date().addingTimeInterval(2))
		let windows = [(history.window, "log"), (rebase.window, "rebase"), (whole.window, "whole"), (picker.window, "pick"),
		               (stashes.window, "stash"), (fileHistory.window, "file")] + (fileHistory.blameWindow.map { [($0.window, "blame")] } ?? [])
		for (window, name) in windows {
			window.displayIfNeeded()
			guard let content = window.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { continue }
			content.drawPicture(in: content.bounds, to: rep)
			print(name, window.title, window.subtitle, NSStringFromSize(content.bounds.size))
			try? rep.pngOnWindowBackground?
				.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-\(name).png")))
		}
	}

	/// Gutter and visible text composed by hand (cacheDisplay of the scroll view ignores the
	/// ruler's content inset), plus the caret layer that cacheDisplay skips.
	func snapshot(to path: String) {
		guard let view = editor.enclosingScrollView else { return }
		// A project window is also saved whole as <png>-window.png (sidebar included).
		// MINORIDE_OPEN=<file> opens a file of the project first.
		if let doc = documents.last, doc.project != nil {
			if let file = ProcessInfo.processInfo.environment["MINORIDE_OPEN"] { open(URL(fileURLWithPath: file)) }
			let window = (documents.last ?? doc).window
			window.displayIfNeeded()
			if let bar = documents.last?.shell.statusBar {
				print("status bar", NSStringFromRect(bar.convert(bar.bounds, to: nil)), bar.summary)
			}
			if ProcessInfo.processInfo.environment["MINORIDE_BOTTOM_CHECK"] != nil { documents.last?.shell.checkBottomPanelButton() }
			if ProcessInfo.processInfo.environment["MINORIDE_LSP_CHECK"] != nil, let doc = documents.last, let project = doc.project, let url = doc.url {
				if let kind = LanguageServerKind.allCases.first(where: { $0.languageID(for: url, in: project.url) != nil }),
				   let services = project.languageServers.all.first(where: { $0.kind == kind }) {
					if kind == .typeScript {
						try? project.setTrusted(true) // for this run only
						services.checkTypeScript(doc)
						try? project.setTrusted(false)
					} else {
						services.checkForSnapshot(doc.editor, url: url, pane: doc.focusedPane, usages: project.usages)
					}
				}
				print("status bar after:", doc.shell.statusBar.summary)
			}
			if let query = ProcessInfo.processInfo.environment["MINORIDE_FIND_IN_PROJECT"], let doc = documents.last, let project = doc.project {
				doc.findInProject(nil)
				project.findInFiles.focus(query: query)
				let deadline = Date().addingTimeInterval(5)
				while !project.findInFiles.isIdle && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
				RunLoop.main.run(until: Date().addingTimeInterval(0.1))
				print("find in project:", project.findInFiles.statusText)
				for row in project.findInFiles.rowsForSnapshot.prefix(12) { print("  ", row) }
			}
			// MINORIDE_UPDATE=<days> offers a newer version that has waited so long, saved as <png>-update.png, and prints its
			// menu. The question before a restart is saved as <png>-restart.png.
			if let days = ProcessInfo.processInfo.environment["MINORIDE_UPDATE"].flatMap(Int.init) { snapshotUpdate(days: days, to: path) }
			// MINORIDE_NOTICE=1 shows the window about an installed update as at a launch, saved as <png>-notice.png.
			if ProcessInfo.processInfo.environment["MINORIDE_NOTICE"] != nil {
				let old = SemanticVersion(major: 0, minor: 1, patch: 0), new = SemanticVersion(major: 0, minor: 2, patch: 0)
				AppUpdates.updater.onNotice?(.installed(from: old, to: new, page: URL(string: "https://github.com")))
				RunLoop.main.run(until: Date().addingTimeInterval(1))
				let window = NSApp.windows.first { $0.isVisible && $0.title == Strings.updates.installedTitle }
				print("notice shown:", window != nil, "blocks:", NSApp.modalWindow != nil || documents.contains { $0.window.attachedSheet != nil }, "takes the keyboard:", window?.isKeyWindow == true)
				if let content = window?.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
					content.drawPicture(in: content.bounds, to: rep)
					try? rep.pngOnWindowBackground?.write(to: URL(fileURLWithPath: path + "-notice.png"))
				}
				window?.close()
			}
			// MINORIDE_HOVER=<byte> shows the description there, saved as <png>-hover.png. With MINORIDE_TYPE it types that text there
			// and saves the popups with completions and parameters as <png>-hover.png and <png>-hover2.png.
			if let place = ProcessInfo.processInfo.environment["MINORIDE_HOVER"].flatMap(Int.init), let doc = documents.last, let project = doc.project {
				try? project.setTrusted(true) // the built-in names come from the installed PHP
				defer { try? project.setTrusted(false) }
				RunLoop.main.run(until: Date().addingTimeInterval(5))
				doc.editor.reveal(place..<place)
				if let typed = ProcessInfo.processInfo.environment["MINORIDE_TYPE"] {
					doc.window.makeFirstResponder(doc.editor)
					for character in typed {
						doc.editor.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
						RunLoop.main.run(until: Date().addingTimeInterval(0.4))
					}
					print("parameters:", doc.focusedPane.signatureHelp?.debugText ?? "none")
				} else {
					doc.focusedPane.hover?.invoke()
					let deadline = Date().addingTimeInterval(5)
					while doc.focusedPane.hover?.isShowing != true, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
					print("hover:", doc.focusedPane.hover?.debugText?.replacingOccurrences(of: "\n", with: " | ") ?? "none")
				}
				for (at, panel) in NSApp.windows.filter({ $0 is NSPanel && $0.isVisible }).enumerated() {
					guard let content = panel.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { continue }
					content.drawPicture(in: content.bounds, to: rep)
					try? rep.pngOnWindowBackground?.write(to: URL(fileURLWithPath: path + "-hover\(at == 0 ? "" : String(at + 1)).png"))
				}
			}
			if let section = ProcessInfo.processInfo.environment["MINORIDE_PANEL"], let doc = documents.last, let project = doc.project {
				NSApp.appearance = NSAppearance(named: .aqua) // readable without a window behind
				// Go asks gopls, which only a trusted project starts, as it does Composer. It is trusted for this run only.
				let isGo = ["go", "ts"].contains(doc.url?.pathExtension) && section != "oxlint"
				let isTrusted = isGo || ["composer", "oxlint"].contains(section)
				if isTrusted { try? project.setTrusted(true) }
				defer { if isTrusted { try? project.setTrusted(false) } }
				let deadline = Date().addingTimeInterval(20)
				while isGo, project.languageServers.endpoint(for: doc.focusedPane.document)?.server.isRunning != true, Date() < deadline {
					RunLoop.main.run(until: Date().addingTimeInterval(0.1))
				}
				RunLoop.main.run(until: Date().addingTimeInterval(2)) // the index
				// MINORIDE_CARET=<byte> says where.
				let caret = ProcessInfo.processInfo.environment["MINORIDE_CARET"].flatMap(Int.init) ?? 0
				switch section {
				case "problems": doc.showProblems(nil)
				case "composer":
					doc.checkComposerPackages(nil)
					let deadline = Date().addingTimeInterval(40)
					while project.composerCheck.isRunning, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
					RunLoop.main.run(until: Date().addingTimeInterval(1))
					for row in project.problems.rowsForSnapshot { print("  ", row) }
				case "servers":
					// Both servers, for a project with a Go and a TypeScript file next to each other.
					for file in (try? FileManager.default.contentsOfDirectory(at: project.url, includingPropertiesForKeys: nil)) ?? [] where ["go", "ts"].contains(file.pathExtension) { open(file) }
					let deadline = Date().addingTimeInterval(20)
					while project.languageServers.all.contains(where: { $0.status != .server(.running) }), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
					doc.showLanguageServers()
				case "oxlint":
					// The opened file as when it is saved, then the whole project.
					NotificationCenter.default.post(name: FileDocument.didSave, object: doc.focusedPane.document)
					for whole in [false, true] {
						if whole { doc.analyzeScripts(nil) }
						RunLoop.main.run(until: Date().addingTimeInterval(0.2))
						let deadline = Date().addingTimeInterval(30)
						while project.oxlint.isRunning, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
						print("oxlint:", project.oxlint.status, project.oxlint.results.count, "files,", doc.focusedPane.document.text.diagnostics.map { "\($0.severity) “\(doc.editor.rope.string(in: $0.range))” \($0.message.prefix(60))" })
					}
					RunLoop.main.run(until: Date().addingTimeInterval(1))
					for row in project.problems.rowsForSnapshot.prefix(12) { print("  ", row) }
				case "outline": doc.showOutline(nil)
				case "hierarchy":
					doc.editor.reveal(caret..<caret)
					doc.showTypeHierarchy(nil)
					RunLoop.main.run(until: Date().addingTimeInterval(2))
				case "calls":
					// One more level is opened.
					doc.editor.reveal(caret..<caret)
					doc.showCallHierarchy(nil)
					RunLoop.main.run(until: Date().addingTimeInterval(2))
					project.calls.expandForSnapshot()
					RunLoop.main.run(until: Date().addingTimeInterval(2))
					for row in project.calls.rowsForSnapshot { print("  ", row) }
				default:
					doc.showProblems(nil)
					doc.shell.bottomPanel?.select(PanelView.usagesSection)
					let rope = doc.editor.rope
					let found = doc.url.map { [NavigationTarget(url: $0, bytes: rope.lineRange(0), in: rope)] }
					project.usages.show("sample") { found }
				}
				RunLoop.main.run(until: Date().addingTimeInterval(1))
			}
			// MINORIDE_FORMAT=1 formats the opened file and prints it, =setup saves the setup dialog as <png>-setup.png,
			// =value the one for a new value in the debugger, =templates the code templates, =template types MINORIDE_TYPE at the end and
			// presses Return, =delete the Safe Delete and =inline the Inline Method dialog for the name at MINORIDE_CARET=<byte>, =constant, =property
			// and =parameter the one for the expression at MINORIDE_CARET=<from>-<to>. =rename changes the project: the name at MINORIDE_CARET=<byte>,
			// or without it the file in the project tree, gets the name MINORIDE_TYPE, or with MINORIDE_ACTION=path|folder it or its folder moves to that path. =sql connects the only database of the project,
			// prints the problems and what is offered (with MINORIDE_USAGES=1 also used) at MINORIDE_CARET=<byte>[,<byte>…] and runs the statement at the last one.
			if let mode = ProcessInfo.processInfo.environment["MINORIDE_FORMAT"], let doc = documents.last {
				let introduced: [String: Selector] = [
					"constant": #selector(DocumentWindow.extractConstant(_:)), "property": #selector(DocumentWindow.extractProperty(_:)),
					"parameter": #selector(DocumentWindow.extractParameter(_:)),
				]
				if ["setup", "delete", "inline", "value", "templates", "markdown", "worktrees", "pulls", "actions", "sql", "rename", "browser", "node"].contains(mode) || introduced[mode] != nil {
					NSApp.appearance = NSAppearance(named: ProcessInfo.processInfo.environment["MINORIDE_DARK"] == nil ? .aqua : .darkAqua) // readable without a window behind
					try? doc.project?.setTrusted(true)
				}
				if mode == "setup" {
					doc.setUpPHPFormatter(nil)
				} else if mode == "template" {
					doc.window.makeFirstResponder(doc.editor)
					doc.editor.reveal(doc.editor.rope.byteCount..<doc.editor.rope.byteCount)
					for character in ProcessInfo.processInfo.environment["MINORIDE_TYPE"] ?? "" {
						doc.editor.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
						RunLoop.main.run(until: Date().addingTimeInterval(0.2))
					}
					doc.editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
				} else if mode == "rename" {
					let sidebar = doc.shell.sidebar, caret = ProcessInfo.processInfo.environment["MINORIDE_CARET"].flatMap { Int($0) }
					RunLoop.main.run(until: Date().addingTimeInterval(2))
					// MINORIDE_SERVER=1 waits for the language server of the file, which needs trust.
					let hasServer = ProcessInfo.processInfo.environment["MINORIDE_SERVER"] != nil
					if hasServer {
						try? doc.project?.setTrusted(true)
						for _ in 0..<300 where !doc.editor.document.hasSemanticTokens { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
						print("server:", doc.editor.document.hasSemanticTokens)
					}
					defer { if hasServer { try? doc.project?.setTrusted(false) } }
					if let caret {
						doc.editor.reveal(caret..<caret)
						// MINORIDE_ACTION=move|signature opens Move Class or Change Signature instead.
						switch ProcessInfo.processInfo.environment["MINORIDE_ACTION"] {
						case "move": doc.focusedPane.codeActions?.moveClass()
						case "signature": doc.focusedPane.codeActions?.changeSignature()
						default: doc.focusedPane.codeActions?.rename()
						}
					} else if let url = doc.url {
						sidebar?.renameForSnapshot(url)
					}
					func sheet() -> RenameSheet? { caret == nil ? sidebar?.renameSheet : doc.focusedPane.codeActions?.renameSheet }
					func wait(_ done: () -> Bool) { for _ in 0..<100 where !done() { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) } }
					wait { sheet() != nil }
					sheet()?.type(ProcessInfo.processInfo.environment["MINORIDE_TYPE"] ?? "")
					wait { sheet()?.isReady == true }
					for at in (ProcessInfo.processInfo.environment["MINORIDE_TICK"] ?? "").split(separator: ",").compactMap({ Int($0) }) { sheet()?.choosePossible(at) }
					RunLoop.main.run(until: Date().addingTimeInterval(0.3))
					print("possible:", sheet()?.possibleForSnapshot.joined(separator: "\n") ?? "")
					print("rename:", sheet()?.statusText ?? "no sheet", sheet()?.rowsForSnapshot ?? [], sheet()?.remarksText ?? "")
					if let content = doc.window.attachedSheet?.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
						content.drawPicture(in: content.bounds, to: rep)
						try? rep.pngOnWindowBackground?.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-rename.png")))
					}
					sheet()?.confirm()
					RunLoop.main.run(until: Date().addingTimeInterval(1))
					// MINORIDE_UNDO=1 presses ⌘Z and answers the question with its first button.
					if ProcessInfo.processInfo.environment["MINORIDE_UNDO"] != nil {
						doc.editor.undo(nil)
						RunLoop.main.run(until: Date().addingTimeInterval(1))
						if let sheet = doc.window.attachedSheet, let content = sheet.contentView {
							print("undo asks:", all(NSTextField.self, in: content).map(\.stringValue).filter { !$0.isEmpty }, all(NSButton.self, in: content).map(\.title))
							all(NSButton.self, in: content).first { $0.title == Strings.codeActions.undoEverywhere }?.performClick(nil)
							RunLoop.main.run(until: Date().addingTimeInterval(1))
						}
						print("edited after undo:", doc.document.isEdited)
					}
					print("renamed, open:", doc.url?.lastPathComponent ?? "", "sheet closed:", sheet() == nil)
				} else if mode == "sql" {
					doc.project?.query.connect()
					RunLoop.main.run(until: Date().addingTimeInterval(3))
					let rope = doc.editor.rope
					for problem in doc.document.text.diagnostics { print("problem:", rope.string(in: problem.range), problem.message) }
					for caret in (ProcessInfo.processInfo.environment["MINORIDE_CARET"] ?? "").split(separator: ",").compactMap({ Int($0) }) {
						doc.editor.reveal(caret..<caret)
						var done = false
						Task {
							let list = await (doc.project?.phpCompletion(for: doc.document) ?? doc.project?.goSQLCompletion(for: doc.document))?(caret, rope)
							print("offered at", caret, list?.items.prefix(8).map { $0.label + ($0.detail.map { " (\($0))" } ?? "") } ?? [], "named string", doc.editor.isInNamedString(caret))
							print("described at", caret, await doc.project?.localHover(for: doc.document)?(caret, rope)?.blocks ?? [])
							if let show = await doc.project?.schemaNavigation(for: doc.document)?(caret, rope) {
								show(doc)
								try? await Task.sleep(for: .seconds(1))
								let outline = doc.shell.rightPanel.flatMap { all(NSOutlineView.self, in: $0).first }
								let row = outline.flatMap { $0.numberOfRows == 0 ? nil : $0.view(atColumn: 0, row: max($0.selectedRow, 0), makeIfNecessary: true) as? NSTableCellView }
								print("leads to", caret, outline?.selectedRow ?? -1, row?.textField?.stringValue ?? "")
								if let front = doc.shell.window.delegate as? DocumentWindow, front !== doc {
									print("opened", front.url?.lastPathComponent ?? "", front.editor.rope.string(in: front.editor.caret..<min(front.editor.caret + 30, front.editor.rope.byteCount)))
								}
								if ProcessInfo.processInfo.environment["MINORIDE_USAGES"] != nil, let menu = outline?.menu {
									menu.delegate?.menuNeedsUpdate?(menu)
									if let item = menu.items.first(where: { $0.title == Strings.menu.findUsages }), let action = item.action {
										NSApp.sendAction(action, to: item.target, from: item)
										try? await Task.sleep(for: .seconds(1))
									}
									while doc.project?.usages.isSearching == true { try? await Task.sleep(for: .milliseconds(100)) }
									print("used at", menu.items.map(\.title), doc.project?.usages.rowsForSnapshot ?? [])
								}
							}
							done = true
						}
						while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
					}
					if let project = doc.project, project.openDatabase == nil {
						// Without a connection the diagram is that of the migrations.
						project.showDiagram(of: nil)
						RunLoop.main.run(until: Date().addingTimeInterval(2))
						if let view = project.diagramWindow?.window.contentView?.superview, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
							view.drawPicture(in: view.bounds, to: rep)
							try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-diagram.png")))
						}
						project.diagramWindow?.window.close()
					} else {
						if ProcessInfo.processInfo.environment["MINORIDE_ACTION"] == "plan" { doc.explainSQLStatement(nil) } else { doc.runSQLStatement(nil) }
					}
				} else if mode == "classes" {
					// The rules and usages of the CSS class at each MINORIDE_CARET, the last ones in the panel.
					RunLoop.main.run(until: Date().addingTimeInterval(2))
					let rope = doc.editor.rope
					for caret in (ProcessInfo.processInfo.environment["MINORIDE_CARET"] ?? "").split(separator: ",").compactMap({ Int($0) }) {
						doc.editor.reveal(caret..<caret)
						var done = false
						Task {
							let found = doc.project?.cssClass(at: caret, of: doc.document)
							let targets = await found?.definitions(caret, rope) ?? []
							print("class at", caret, found?.name ?? "none", "rules:", targets.map { NavigationController.place($0, root: doc.project?.url) })
							doc.findUsages(nil)
							try? await Task.sleep(for: .milliseconds(200))
							while doc.project?.usages.isSearching == true { try? await Task.sleep(for: .milliseconds(100)) }
							print("used at", doc.project?.usages.rowsForSnapshot ?? [])
							done = true
						}
						while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
					}
				} else if mode == "actions" {
					// The runs of GitHub Actions, MINORIDE_TYPE=<commit> selects one. The status bar shows that run as if it were pushed.
					RunLoop.main.run(until: Date().addingTimeInterval(2))
					let commit = ProcessInfo.processInfo.environment["MINORIDE_TYPE"]
					doc.gitShowActions(nil)
					RunLoop.main.run(until: Date().addingTimeInterval(1))
					doc.project?.git.actionsWindow?.select(commit: commit)
					RunLoop.main.run(until: Date().addingTimeInterval(10))
					doc.project?.runWatch.show(.failed, commit: commit, names: ["CI"])
					doc.project?.git.actionsWindow?.printForSnapshot()
					if let content = doc.project?.git.actionsWindow?.window.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
						content.drawPicture(in: content.bounds, to: rep)
						try? rep.pngOnWindowBackground?.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-page.png")))
					}
				} else if mode == "worktrees" || mode == "pulls" {
					RunLoop.main.run(until: Date().addingTimeInterval(2))
					if mode == "pulls" { doc.gitShowPullRequests(nil) } else { doc.gitShowWorktrees(nil) }
					RunLoop.main.run(until: Date().addingTimeInterval(5))
					let title = mode == "pulls" ? Strings.pullRequests.title : Strings.worktrees.title
					if let content = NSApp.windows.first(where: { $0.title == title })?.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
						content.drawPicture(in: content.bounds, to: rep)
						try? rep.pngOnWindowBackground?.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-page.png")))
					}
				} else if mode == "markdown" {
					doc.showMarkdownPreview(nil)
					RunLoop.main.run(until: Date().addingTimeInterval(3))
					var done = false
					MarkdownPreview.preview(of: doc.document)?.web.takeSnapshot(with: nil) { image, error in
						if let error { print("preview:", error) }
						let rep = image?.cgImage(forProposedRect: nil, context: nil, hints: nil).map(NSBitmapImageRep.init(cgImage:))
						print("preview:", image?.size ?? .zero, rep?.pixelsWide ?? 0, path)
						try? rep?.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-page.png")))
						done = true
					}
					while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
				} else if mode == "templates" {
					doc.editCodeTemplates(nil)
				} else if mode == "value" {
					doc.showDebugger()
					doc.project?.debugPanel.askValue(of: DebugValueTarget(name: "$list['name']", context: 0, frame: 0, literal: "'Ann'"), text: "'Ann'")
				} else if mode == "browser" || mode == "node" {
					// =browser is the dialog. MINORIDE_TYPE=<address> debugs that page without a window, with a breakpoint at the line of MINORIDE_CARET=<byte>.
					// =node debugs the file, or its tests with MINORIDE_ACTION=tests, or the one at the caret with =cursor.
					let environment = ProcessInfo.processInfo.environment, address = environment["MINORIDE_TYPE"]
					if mode == "node" || address != nil, let debugger = doc.project?.debugger {
						let caret = environment["MINORIDE_CARET"].flatMap(Int.init) ?? 0, text = doc.document.text, line = text.rope.line(containing: caret)
						print("breakpoints:", text.allowsBreakpoints)
						if !text.breakpoints.contains(where: { $0.line == line }) { text.toggleBreakpoint(line: line) }
						doc.showDebugger()
						var output = ""
						let shown = debugger.onOutput
						debugger.onOutput = { output += $0; shown?($0) }
						if let address, let browser = BrowserTarget.browsers().first {
							debugger.start(BrowserTarget(address: address, browser: browser.id), in: browser, arguments: ["--headless=new", "--use-mock-keychain"])
						} else {
							doc.editor.reveal(caret..<caret)
							let action = switch environment["MINORIDE_ACTION"] {
							case "tests": #selector(DocumentWindow.debugFileTests(_:))
							case "cursor": #selector(DocumentWindow.debugTestAtCursor(_:))
							default: #selector(DocumentWindow.debugFile(_:))
							}
							for _ in 0..<50 where doc.validateDebugItem(action) != true { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
							print("applies:", doc.validateDebugItem(action) ?? false)
							doc.perform(action, with: nil)
						}
						let deadline = Date().addingTimeInterval(30)
						while debugger.variables.isEmpty, debugger.state != .idle, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
						RunLoop.main.run(until: Date().addingTimeInterval(1))
						print("debugger:", debugger.status, debugger.frames.map { "\($0.function) \($0.file?.lastPathComponent ?? "-"):\($0.line)" }, debugger.variables.map { "\($0.name)=\($0.value)" })
						// MINORIDE_WATCH=<expression> watches it, and runs it anyway when it was refused.
						if let watch = environment["MINORIDE_WATCH"] {
							debugger.addWatch(watch)
							RunLoop.main.run(until: Date().addingTimeInterval(0.5))
							print("watch:", debugger.watchValues.map { "\($0.name)=\($0.value)" })
							if let index = debugger.watches.firstIndex(of: watch), debugger.canEvaluateAnyway(at: index) {
								debugger.evaluateAnyway(at: index)
								RunLoop.main.run(until: Date().addingTimeInterval(0.5))
								print("anyway:", debugger.watchValues.map { "\($0.name)=\($0.value)" })
							}
						}
						if let content = doc.window.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
							content.drawPicture(in: content.bounds, to: rep)
							try? rep.pngOnWindowBackground?.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-debug.png")))
						}
						if environment["MINORIDE_WATCH"] != nil { debugger.removeWatch(at: debugger.watches.count - 1) }
						debugger.step(.resume)
						RunLoop.main.run(until: Date().addingTimeInterval(2))
						print("output:", output, debugger.status, debugger.frames.first?.line ?? 0)
						debugger.stop()
					} else {
						doc.debugInBrowser(nil)
					}
				} else if mode == "delete" || mode == "inline" {
					let caret = ProcessInfo.processInfo.environment["MINORIDE_CARET"].flatMap(Int.init) ?? 0
					doc.editor.reveal(caret..<caret)
					if mode == "delete" { doc.safeDelete(nil) } else { doc.inlineSymbol(nil) }
				} else if let command = introduced[mode] {
					let ends = (ProcessInfo.processInfo.environment["MINORIDE_CARET"] ?? "").split(separator: "-").compactMap { Int($0) }
					if ends.count == 2, ends[0] <= ends[1] { doc.editor.reveal(ends[0]..<ends[1]) }
					doc.perform(command, with: nil)
				} else {
					doc.formatCode(nil)
				}
				RunLoop.main.run(until: Date().addingTimeInterval(2))
				if let sheet = doc.window.attachedSheet, let content = sheet.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
					// The system draws the background of a dialog outside its views.
					NSGraphicsContext.saveGraphicsState()
					NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
					NSApp.effectiveAppearance.performAsCurrentDrawingAppearance {
						NSColor.windowBackgroundColor.setFill()
						content.bounds.fill()
					}
					NSGraphicsContext.restoreGraphicsState()
					content.drawPicture(in: content.bounds, to: rep)
					func images(_ view: NSView) -> [NSImageView] { (view as? NSImageView).map { [$0] } ?? view.subviews.flatMap(images) }
					print("dialog", type(of: sheet), "background", sheet.backgroundColor ?? .clear, "opaque", sheet.isOpaque,
					      "effects", sheet.contentView?.superview?.subviews.map { String(describing: type(of: $0)) } ?? [],
					      "images", images(content).map { "\($0.image?.name() ?? "unnamed") \($0.frame.size) hidden \($0.isHiddenOrHasHiddenAncestor)" })
					try? rep.pngOnWindowBackground?
						.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-setup.png")))
				}
				print(doc.editor.rope.string)
			}
			// MINORIDE_XDEBUG=1 opens the Xdebug section and waits for its checks (verify with =2).
			if let mode = ProcessInfo.processInfo.environment["MINORIDE_XDEBUG"], let doc = documents.last, let project = doc.project {
				try? project.setTrusted(true)
				doc.showXdebugCheck(nil)
				if mode == "2" { project.xdebug.run(verify: true) }
				let deadline = Date().addingTimeInterval(30)
				RunLoop.main.run(until: Date().addingTimeInterval(0.2))
				while project.xdebug.isChecking && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
				RunLoop.main.run(until: Date().addingTimeInterval(0.3))
				// The section alone in a window with a solid background, as it looks in the panel.
				let standalone = XdebugPanel(project: project)
				standalone.run(verify: mode == "2")
				while standalone.isChecking && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
				let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 340), styleMask: [.titled], backing: .buffered, defer: false)
				let box = NSView(frame: host.contentLayoutRect)
				box.wantsLayer = true
				box.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
				standalone.view.frame = box.bounds
				box.addSubview(standalone.view)
				host.contentView = box
				host.displayIfNeeded()
				if let rep = box.bitmapImageRepForCachingDisplay(in: box.bounds) {
					box.drawPicture(in: box.bounds, to: rep)
					try? rep.pngOnWindowBackground?.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-xdebug.png")))
				}
			}
			if let query = ProcessInfo.processInfo.environment["MINORIDE_QUICKOPEN"], let doc = documents.last {
				switch ProcessInfo.processInfo.environment["MINORIDE_QUICKOPEN_MODE"] {
				case "symbols": doc.goToSymbol(nil)
				case "actions": doc.findAction(nil)
				case "services": doc.showNetteServices(nil)
				case "everything": doc.searchEverywhere(nil)
				default: doc.openQuickly(nil)
				}
				let panel = window.childWindows?.compactMap { $0 as? QuickOpenPanel }.first
				panel?.typeForSnapshot(query)
				let deadline = Date().addingTimeInterval(8)
				while panel?.rowsForSnapshot.isEmpty != false && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
				RunLoop.main.run(until: Date().addingTimeInterval(2)) // the other sources
				print("quick open", NSStringFromRect(panel?.frame ?? .zero), "in", NSStringFromRect(window.frame))
				for row in panel?.rowsForSnapshot ?? [] { print("  ", row) }
				if let panel, let content = panel.contentView { // header beside the tabs, footer hint, empty footer
					let points = [NSPoint(x: 500, y: panel.frame.height - 45), NSPoint(x: 40, y: 13), NSPoint(x: 600, y: 13)]
					print("drags", panel.isMovable, panel.isMovableByWindowBackground, points.map { content.hitTest($0)?.mouseDownCanMoveWindow ?? false })
				}
				if let content = panel?.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
					if let place = ProcessInfo.processInfo.environment["MINORIDE_QUICKOPEN_DARK"] { panel?.appearance = NSAppearance(named: place == "0" ? .aqua : .darkAqua) }
					panel?.displayIfNeeded()
					content.drawPicture(in: content.bounds, to: rep)
					try? rep.pngOnWindowBackground?.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-quickopen.png")))
				}
			}
			if let content = window.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
				content.drawPicture(in: content.bounds, to: rep)
				try? rep.pngOnWindowBackground?.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-window.png")))
			}
		}
		// MINORIDE_BLAME=name|email|both shows the blame column with made-up commits (every 3rd line a new one).
		if let style = ProcessInfo.processInfo.environment["MINORIDE_BLAME"] {
			let doc = editor.document
			doc.gitBase = LineChanges.lines(doc.rope.string)
			doc.blame = (0..<doc.rope.lineCount).map { line in
				let who = ["Michal Novák", "Jana Králová", "Petr Svoboda"][line / 3 % 3]
				return GitBlameLine(hash: String(format: "%040x", line / 3 + 1), author: who, email: who.lowercased().prefix(5) + "@example.com",
				                    date: Date(timeIntervalSinceNow: -Double(line / 3 + 1) * 86_400 * 9), summary: "commit \(line / 3)", text: "")
			}
			EditorView.blameAuthor = EditorView.BlameAuthor(rawValue: style) ?? .name
			EditorView.showsBlameColumn = true
			RunLoop.main.run(until: Date().addingTimeInterval(0.3))
			print("blame column", editor.annotateWidth, doc.blame.count)
		}
		// MINORIDE_FOLD=<line> folds the region headed by that line (1-based).
		if let line = ProcessInfo.processInfo.environment["MINORIDE_FOLD"].flatMap(Int.init) { editor.toggleFold(atLine: line - 1) }
		if let line = ProcessInfo.processInfo.environment["MINORIDE_SCROLL"].flatMap(Int.init) {
			editor.scroll(NSPoint(x: 0, y: editor.y(ofLine: line - 1)))
		}
		if let split = ProcessInfo.processInfo.environment["MINORIDE_SPLIT"], let doc = documents.last {
			doc.split(vertical: split != "down")
			for pane in [doc.editor, doc.splitEditor].compactMap({ $0 }) {
				print("pane", pane.enclosingScrollView.map { NSStringFromRect($0.convert($0.bounds, to: nil)) } ?? "-",
				      "editor", NSStringFromSize(pane.frame.size), "caret", pane.caret, "first responder", doc.window.firstResponder === pane)
			}
		}
		// MINORIDE_HISTORY=1 fills a temporary Local History with two versions of the file and
		// also saves its window as <png>-history.png (the file itself is not written).
		if ProcessInfo.processInfo.environment["MINORIDE_HISTORY"] != nil, let doc = documents.last, let url = doc.url {
			let history = LocalHistory(root: FileManager.default.temporaryDirectory.appendingPathComponent("MinorIDE-history-\(UUID().uuidString)"))
			FileDocument.history = history
			let text = doc.document.text.rope.string
			try? history.record(Data(("// older\n" + text).utf8), for: url.standardizedFileURL.path, date: Date().addingTimeInterval(-90_000))
			try? history.record(Data(text.replacingOccurrences(of: "\n", with: "\n\n", options: [], range: text.range(of: "\n")).utf8), for: url.standardizedFileURL.path)
			// With MINORIDE_HISTORY=change also a change of two files, clicked and taken back.
			if ProcessInfo.processInfo.environment["MINORIDE_HISTORY"] == "change", let root = doc.project?.url {
				let one = root.appendingPathComponent("app/Show.php"), two = root.appendingPathComponent("app/templates/show.latte")
				let texts = ["<?php\n\nclass Show\n{\n\tpublic function show(): void\n\t{\n\t}\n}\n", "<h1>Show</h1>\n{link show}\n"]
				let files = zip([one, two], texts).map { url, text in
					let at = text.range(of: "show").map { text[..<$0.lowerBound].utf8.count } ?? 0, before = Rope(text)
					var after = before
					ChangeSet([(at..<at + 4, "detail")]).apply(to: &after)
					return WorkspaceChange.File(url: url, movedTo: url == two ? root.appendingPathComponent("app/templates/detail.latte") : nil, edits: [(at..<at + 4, "detail")], before: before, after: after)
				}
				try? ChangeHistory(history).save(.init(id: UUID(), title: Strings.codeActions.renameSymbol(name: "show"), date: Date(), files: files.enumerated().map { $1.saved(isUndone: $0 == 0) }))
				doc.showProjectHistory(nil)
			} else {
				doc.showLocalHistory(nil)
			}
			if let window = NSApp.windows.first(where: { $0.subtitle == Strings.menu.localHistory }), let content = window.contentView {
				if ProcessInfo.processInfo.environment["MINORIDE_HISTORY"] == "change", let table = all(NSTableView.self, in: content).first {
					table.selectRowIndexes([1], byExtendingSelection: false)
					table.menu.map { $0.delegate?.menuNeedsUpdate?($0) }
				}
				window.displayIfNeeded()
				print("history", NSStringFromSize(content.bounds.size), doc.document.versions.count)
				if let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
					content.drawPicture(in: content.bounds, to: rep)
					try? rep.pngOnWindowBackground?.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-history.png")))
				}
			}
			try? FileManager.default.removeItem(at: history.root)
		}
		// MINORIDE_FIND=<query> opens Find and Replace first and also saves the bar as <png>-find.png.
		if let query = ProcessInfo.processInfo.environment["MINORIDE_FIND"], let doc = documents.last {
			doc.showFindBar(replace: true)
			doc.find.origin = 0
			doc.find.query.text = query
			doc.findBarView.syncFromController()
			let deadline = Date().addingTimeInterval(2)
			while doc.find.matches.isEmpty && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
			doc.findBarView.updateStatus()
			doc.window.displayIfNeeded()
			let bar = doc.findBarView
			if let rep = bar.bitmapImageRepForCachingDisplay(in: bar.bounds) {
				bar.drawPicture(in: bar.bounds, to: rep)
				try? rep.pngOnWindowBackground?.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-find.png")))
			}
		}
		editor.window?.makeFirstResponder(editor)
		editor.window?.displayIfNeeded()
		guard let canvas = view.bitmapImageRepForCachingDisplay(in: view.bounds),
		      let ctx = NSGraphicsContext(bitmapImageRep: canvas) else { return }
		NSGraphicsContext.current = ctx
		ctx.cgContext.scaleBy(x: CGFloat(canvas.pixelsWide) / view.bounds.width, y: CGFloat(canvas.pixelsHigh) / view.bounds.height)
		// The bitmap context is not flipped. The scroll view may be.
		func canvasY(_ y: CGFloat) -> CGFloat { view.isFlipped ? view.bounds.height - y : y }
		NSColor.textBackgroundColor.setFill()
		view.bounds.fill()
		for part in [editor, editor.gutter] as [NSView?] { // the gutter floats over the text's inset
			// The ruler is not clipped by the scroll view, so its visibleRect can exceed its bounds.
			let visible = part?.visibleRect.intersection(part?.bounds ?? .zero) ?? .zero
			guard let part, let rep = part.bitmapImageRepForCachingDisplay(in: visible) else { continue }
			part.drawPicture(in: visible, to: rep)
			let r = part.convert(visible, to: view)
			rep.draw(in: NSRect(x: r.minX, y: canvasY(r.maxY), width: r.width, height: r.height))
		}
		let origin = editor.convert(NSPoint.zero, to: view)
		ctx.cgContext.translateBy(x: origin.x, y: canvasY(origin.y))
		ctx.cgContext.scaleBy(x: 1, y: canvasY(editor.convert(NSPoint(x: 0, y: 1), to: view).y) - canvasY(origin.y))
		editor.renderCarets(in: ctx.cgContext)
		NSGraphicsContext.current = nil
		try? canvas.pngOnWindowBackground?.write(to: URL(fileURLWithPath: path))
	}
}

/// The views of a type in `view`, itself included.
@MainActor
func all<V: NSView>(_ type: V.Type, in view: NSView) -> [V] {
	(view as? V).map { [$0] } ?? view.subviews.flatMap { all(type, in: $0) }
}

extension AppDelegate {
	private func snapshotUpdate(days: Int, to path: String) {
		func save(_ window: NSWindow, _ name: String) {
			RunLoop.main.run(until: Date().addingTimeInterval(1))
			guard let view = window.contentView?.superview, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
			view.drawPicture(in: view.bounds, to: rep)
			try? rep.pngOnWindowBackground?.write(to: URL(fileURLWithPath: path + name))
		}
		guard let shell = documents.last?.shell else { return }
		let updater = AppUpdates.updater
		AppUpdates.observe()
		updater.simulateWaiting(SemanticVersion(major: 1, minor: 2, patch: 3), days: days)
		save(shell.window, "-update.png")
		print("reminder:", updater.showsReminder, "button:", shell.updateButton.window != nil, "menu:", shell.updateMenu().items.map(\.title))
		if updater.showsReminder {
			updater.closeReminder()
			save(shell.window, "-update-closed.png")
			print("closed, reminder:", !shell.updateBanner.isHidden, "button:", shell.updateButton.window != nil)
		}
		print("running:", runningWork)
		let alert = Self.restartQuestion(["npm run dev", "htop", "go test ./...", Strings.updates.debugging, Strings.updates.databaseQuery])
		alert.layout()
		save(alert.window, "-restart.png")
	}
}
#endif
