import MinorUpdater
import AppKit

// Usage: MinorIDE [file]   opens a file. Debug builds have more arguments (see Snapshot.swift).

// The allocator has read it by now (LSEnvironment of Info.plist). Tools must not inherit it.
unsetenv("MallocSpaceEfficient")
AppLanguage.start()
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
	private(set) var documents: [DocumentWindow] = []
	/// Snapshot runs ignore files AppKit passes from the command line. Set at init: AppKit
	/// delivers files to open before applicationDidFinishLaunching.
#if DEBUG
	private let utilityMode = ["--snapshot", "--dump-menu", "--l10n-sample"].contains(CommandLine.arguments.dropFirst().first ?? "")
#else
	private let utilityMode = false
#endif

	/// Editor of the most recently opened window (snapshot runs use it).
	var editor: EditorView! { documents.last?.editor }

	/// Shift pressed twice in a row, with no key between, opens Search Everywhere (as in PhpStorm).
	private func installSearchEverywhereGesture() {
		var lastPress: TimeInterval = 0
		NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .leftMouseDown]) { event in
			guard event.type == .flagsChanged else {
				lastPress = 0
				return event
			}
			let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
			if flags == .shift {
				if event.timestamp - lastPress < 0.4 {
					lastPress = 0
					NSApp.sendAction(#selector(DocumentWindow.searchEverywhere(_:)), to: nil, from: nil)
				} else {
					lastPress = event.timestamp
				}
			} else if !flags.isEmpty {
				lastPress = 0
			}
			return event
		}
	}

	func applicationDidFinishLaunching(_ notification: Notification) {
		let menu = MainMenu.build(target: self)
		NSApp.mainMenu = menu
		MenuIcons.applyWhenOpened(menu)
		let args = CommandLine.arguments.dropFirst()
		WindowFrameKeeper.enabled = !utilityMode
		if utilityMode { setvbuf(stdout, nil, _IOLBF, 0) } // results survive even if the run is killed
#if DEBUG
		if runUtility(args) { return }
#endif
		NSWindow.allowsAutomaticWindowTabbing = false // the tabs are the window's own (FileTabStrip)
		Self.loadEditorSettings()
		if !utilityMode { installSearchEverywhereGesture() }
		if !utilityMode { AppUpdates.start() }
		// The automatic font follows the displays being connected or removed.
		NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
			MainActor.assumeIsolated { Self.loadEditorSettings() }
		}
		watchUserSettings()
		observeFocusForAutoSave()
		ToolsModel.shared.loadEnvironment() // D22: PATH of the login shell, for tools started later
		SecureKeyboardEntry.observe()
		if !utilityMode {
			let history = LocalHistory()
			FileDocument.history = history
			// At launch and then daily, the size of Local History every hour, for an application that stays open.
			Task.detached(priority: .utility) {
				var hours = 0
				repeat {
					if hours % 24 == 0 {
						PHPStubs.prune()
						TemporaryFiles.sweep()
					}
					hours += 1
					// Read each time, so a new limit counts within an hour.
					history.trim(to: (SettingsFile.load(SettingsFile.userURL)?.localHistoryLimit ?? LocalHistory.defaultLimit) << 20)
				} while (try? await Task.sleep(for: .seconds(3600))) != nil
			}
		}
		let backups = BackupStore()
		let session = Session.take() // read once even when not restored
		if let file = Self.fileArgument(args) {
			open(URL(fileURLWithPath: file))
		} else if let session {
			restore(session)
		}
		let recovered = recover(from: backups) // left behind by a crash
		FileDocument.backups = backups
		if documents.isEmpty { showWelcome(nil) }
		if recovered > 0 { tellRecovered(recovered) }
		NSApp.activate()
	}

	/// The file given on the command line (`MinorIDE file`). Xcode and its test runner start the app with
	/// options such as `-NSTreatUnknownArgumentsAsOpen NO`, which are not files.
	static func fileArgument(_ args: some Collection<String>) -> String? {
		args.first.flatMap { $0.hasPrefix("-") ? nil : $0 }
	}

	func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

	/// Untitled window.
	func openWindow(text: String, title: String) {
		add(DocumentWindow(text: text))
	}

	/// Opens a file or a folder (project), or brings its window to front when already open.
	/// A file inside an open project opens as a tab of that project's window.
	func open(_ url: URL) { open(url, from: nil) }

	/// `from`: the project a jump starts in, a file outside every project (Go's standard library,
	/// the module cache) opens as its tab, and the project's language server takes it.
	func open(_ url: URL, from origin: Project?) {
		let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
		if isFolder { return openProject(url) }
		if let existing = documents.first(where: { $0.pane(showing: url) != nil }) {
			existing.show()
			existing.focus(url)
			return
		}
		guard let file = loadText(url) else { return }
		// The innermost project wins when projects are nested.
		let project = projects.filter { $0.contains(url) }.max { $0.url.path.count < $1.url.path.count } ?? origin
			?? RemoteCopy(at: url).flatMap { copy in projects.first { $0.url.path == copy.project } }
		if let project, !project.contains(url), RemoteCopy(at: url) == nil { project.languageServers.adopt(url) }
		if let project { addTab(file, in: project) } else { addLoose(file) }
		if RemoteCopy(at: url) == nil { NSDocumentController.shared.noteNewRecentDocumentURL(url) }
	}

	/// Opens a file and selects a place in it: a line (0-based) or a byte range.
	func open(_ url: URL, line: Int? = nil, range: Range<Int>? = nil, inSplitOf window: DocumentWindow? = nil,
	          from origin: Project? = nil) {
		if let window { open(url, inSplitOf: window) } else { open(url, from: origin) }
		guard line != nil || range != nil,
		      let pane = documents.lazy.compactMap({ $0.pane(showing: url) }).first else { return }
		if let range { pane.editor.reveal(range) } else if let line { pane.editor.reveal(line: line) }
		pane.editor.window?.makeFirstResponder(pane.editor)
	}

	/// Opens a file of the project in the other pane of `window`'s editor.
	func open(_ url: URL, inSplitOf window: DocumentWindow) {
		guard let file = loadText(url) else { return }
		if let project = window.project, !project.contains(url) { project.languageServers.adopt(url) }
		window.openInSplit(file)
		NSDocumentController.shared.noteNewRecentDocumentURL(url)
	}

	/// The open document of a file, or the file loaded, nil (after telling the user) for a
	/// binary file or a read error.
	private func loadText(_ url: URL) -> FileDocument? {
		if let open = FileDocument.document(for: url) { return open }
		// Only a regular file is sniffed: a FIFO or a link to a device would block for good.
		// `load` refuses those.
		if let head = BoundedRead.head(url, count: 8192), TextFile.looksBinary(head) {
			refuseBinary(url)
			return nil
		}
		do {
			return try FileDocument.load(url)
		} catch {
			NSAlert(error: error).runModal()
			return nil
		}
	}

	/// Binary files are not opened as text. Finder (Space for Quick Look) can show them.
	private func refuseBinary(_ url: URL) {
		let alert = NSAlert()
		alert.messageText = Strings.app.notTextFile(name: url.lastPathComponent)
		alert.informativeText = Strings.app.notTextFileInfo
		alert.addButton(withTitle: Strings.app.showHex)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.addButton(withTitle: Strings.common.showInFinder)
		let respond = { [weak self] (response: NSApplication.ModalResponse) in
			switch response {
			case .alertFirstButtonReturn: self?.showHex(url)
			case .alertThirdButtonReturn: NSWorkspace.shared.activateFileViewerSelecting([url])
			default: break
			}
		}
		if let window = NSApp.keyWindow {
			alert.beginSheetModal(for: window) { response in MainActor.assumeIsolated { respond(response) } }
		} else {
			respond(alert.runModal())
		}
	}

	private var hexWindows: [HexWindow] = []

	private func showHex(_ url: URL) {
		let hex = HexWindow(url: url)
		hex.onClose = { [weak self, weak hex] in self?.hexWindows.removeAll { $0 === hex } }
		hexWindows.append(hex)
	}

	private var projects: [Project] = []
	var runningWork: [String] { projects.flatMap(\.runningWork) }

	/// The other projects need not ask for a language server that is there now.
	func installed(_ kind: LanguageServerKind) {
		for project in projects { project.languageServers.all.first { $0.kind == kind }?.foundElsewhere() }
	}


	/// Renamed files (or files in a renamed folder) follow the new path.
	func filesMoved(from old: URL, to new: URL) {
		let oldPath = old.stablePath
		for doc in FileDocument.all {
			guard let path = doc.url?.stablePath else { continue }
			if path == oldPath {
				doc.fileMoved(to: new)
			} else if path.hasPrefix(oldPath + "/") {
				doc.fileMoved(to: URL(fileURLWithPath: new.path + path.dropFirst(oldPath.count)))
			}
		}
	}
	/// Folders of open files outside projects, watched for changes on disk.
	private var looseWatcher: FileWatcher?

	private func watchLooseFiles() {
		looseWatcher?.stop()
		let files = documents.filter { $0.project == nil }.flatMap(\.documents)
		let folders = Set(files.compactMap { $0.url?.deletingLastPathComponent().path })
		looseWatcher = FileWatcher(paths: Array(folders)) { paths in
			Self.checkDisk(changed: paths)
		}
	}
	/// Files of closed windows, newest last (File › Reopen Closed Tab).
	private var closedFiles: [URL] = []

	@objc func reopenClosedTab(_ sender: Any?) {
		while let url = closedFiles.popLast() {
			guard FileManager.default.fileExists(atPath: url.path) else { continue }
			return open(url)
		}
	}

	func applicationDidBecomeActive(_ notification: Notification) {
		FileDocument.all.forEach { $0.checkDisk() } // git checkout or another editor while away
	}

	/// Opens a folder in a project window with the file tree, an empty editor until a file
	/// is opened, which then replaces it.
	func openProject(_ url: URL) {
		let root = url.standardizedFileURL
		if let shell = documents.first(where: { $0.project?.url == root })?.shell {
			shell.show()
			return
		}
		let project = Project(root: root)
		project.onFiles = { paths in Self.checkDisk(changed: paths) }
		projects.append(project)
		add(DocumentWindow(text: "", project: project))
		NSDocumentController.shared.noteNewRecentDocumentURL(root)
	}

	/// Open files among `paths` (FSEvents) compare themselves with the disk, a changed
	/// settings file re-resolves the format of every open file.
	private static func checkDisk(changed paths: [String]) {
		let changed = Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
		if changed.contains(where: isSettingsFile) {
			FileDocument.all.forEach { $0.settingsChanged() }
			loadEditorSettings()
		}
		FileDocument.all.filter { $0.url.map { changed.contains($0.standardizedFileURL.path) } ?? false }.forEach { $0.checkDisk() }
	}

	private static func isSettingsFile(_ path: String) -> Bool {
		path.hasSuffix("/.editorconfig") || path.hasSuffix("/.minoride/settings.json") || path == SettingsFile.userURL.standardizedFileURL.path
	}

	/// Auto-save (settings.json "auto_save"): a window losing focus (another tab or window)
	/// saves its files, the app losing focus saves all.
	private func observeFocusForAutoSave() {
		let center = NotificationCenter.default
		center.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] note in
			guard let window = note.object as? NSWindow else { return }
			let id = ObjectIdentifier(window)
			MainActor.assumeIsolated {
				guard let tab = self?.documents.first(where: { ObjectIdentifier($0.window) == id })?.shell.current else { return }
				self?.autoSave(tab)
			}
		}
		center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
			MainActor.assumeIsolated {
				guard Self.autoSaveEnabled else { return }
				FileDocument.all.forEach { $0.autoSave() }
			}
		}
	}

	/// The user leaves `tab`. A sheet taking the focus (Save changes?) must not save before the answer.
	func autoSave(_ tab: DocumentWindow) {
		guard Self.autoSaveEnabled, tab.window.attachedSheet == nil else { return }
		tab.documents.forEach { $0.autoSave() }
	}

	/// Settings every editor shares (settings.json in Application Support).
	static func loadEditorSettings() {
		let settings = SettingsFile.load(SettingsFile.userURL)
		EditorView.wrapsLines = settings?.wrapLines ?? false
		EditorView.showsInlayHints = settings?.inlayHints ?? true
		EditorView.showsBlameColumn = settings?.blameColumn ?? false
		EditorView.blameAuthor = settings?.blameAuthor.flatMap(EditorView.BlameAuthor.init(rawValue:)) ?? .name
		EditorView.codeColors = settings?.colorTheme.flatMap(CodeColors.init(rawValue:)) ?? .muted
		var size = settings?.fontSize
#if DEBUG
		size = ProcessInfo.processInfo.environment["MINORIDE_FONT_SIZE"].flatMap(Double.init) ?? size
#endif
		EditorView.editorFont = EditorView.font(family: settings?.fontFamily, size: size.map { CGFloat($0) })
	}

	/// View › Wrap Lines: switches wrapping in every editor and keeps it in settings.json.
	@objc func toggleWrapLines(_ sender: Any?) {
		EditorView.wrapsLines.toggle()
		let url = SettingsFile.userURL
		try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
		if let data = try? SettingsFile.updating(try? Data(contentsOf: url), section: nil, key: "wrap_lines", value: .bool(EditorView.wrapsLines)) {
			try? data.write(to: url, options: .atomic)
		}
	}

	/// View › Show Hints in Code: parameter names and types in every editor, kept in settings.json.
	@objc func toggleInlayHints(_ sender: Any?) {
		EditorView.showsInlayHints.toggle()
		// They are looked for only while they show.
		if EditorView.showsInlayHints {
			for project in projects { project.languageServers.refreshSemanticTokens() }
			for document in FileDocument.all { document.text.scheduleSyntaxCheck() }
		}
		let url = SettingsFile.userURL
		try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
		if let data = try? SettingsFile.updating(try? Data(contentsOf: url), section: nil, key: "inlay_hints", value: .bool(EditorView.showsInlayHints)) {
			try? data.write(to: url, options: .atomic)
		}
	}

	/// Git › Annotate with Git Blame: the blame column in every editor, kept in settings.json.
	@objc func toggleBlameColumn(_ sender: Any?) {
		EditorView.showsBlameColumn.toggle()
		let url = SettingsFile.userURL
		try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
		if let data = try? SettingsFile.updating(try? Data(contentsOf: url), section: nil, key: "blame_column", value: .bool(EditorView.showsBlameColumn)) {
			try? data.write(to: url, options: .atomic)
		}
	}

	private static var autoSaveEnabled: Bool { SettingsFile.load(SettingsFile.userURL)?.autoSave ?? false }

	/// User settings (settings.json in Application Support), watched while the app runs.
	private var settingsWatcher: FileWatcher?

	private func watchUserSettings() {
		let folder = SettingsFile.userURL.deletingLastPathComponent()
		try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		settingsWatcher = FileWatcher(paths: [folder.path]) { paths in Self.checkDisk(changed: paths) }
	}

	/// An untitled SQL file in a new tab of the project.
	func newQuery(in project: Project, text: String = "") {
		let file = FileDocument(text: text)
		file.text.language = .sql
		addTab(file, in: project)
	}

	/// Opens a file as a tab of the project's window, after the tab in front.
	private func addTab(_ file: FileDocument, in project: Project) {
		guard let shell = documents.last(where: { $0.project === project })?.shell else {
			return add(DocumentWindow(document: file, project: project))
		}
		let front = shell.current
		addTab(file, to: shell)
		// The empty editor a project opens with gives way to the first file.
		if let front, front.panes.count == 1, front.url == nil, !front.document.isEdited, front.editor.rope.isEmpty { shell.remove(front) }
	}

	private func addTab(_ file: FileDocument, to shell: WorkspaceWindow) {
		let tab = DocumentWindow(document: file, project: shell.project, in: shell)
		documents.append(tab)
		observeClose(tab)
		tab.show()
	}

	/// A file outside projects has a window of its own, a tab only when the system prefers tabs.
	private func addLoose(_ file: FileDocument) {
		let shell = documents.last { $0.project == nil && $0.window.isVisible }?.shell
		let prefersTabs = switch NSWindow.userTabbingPreference {
		case .always: true
		case .inFullScreen: shell?.window.styleMask.contains(.fullScreen) == true
		default: false
		}
		guard prefersTabs, let shell else { return add(DocumentWindow(document: file)) }
		addTab(file, to: shell)
		watchLooseFiles()
	}

	private func add(_ doc: DocumentWindow) {
		let previous = documents.last?.window
		// A loose file takes the saved place only when no other loose file window is open.
		let restoring = doc.project != nil || !documents.contains { $0.project == nil && $0.window.isVisible }
		documents.append(doc)
		doc.show(after: previous, restoring: restoring)
		observeClose(doc)
		if doc.project == nil && doc.url != nil { watchLooseFiles() }
		WelcomeWindow.shared.close() // after the new window shows, so the app does not quit
	}

	private func observeClose(_ doc: DocumentWindow) {
		doc.onClosed = { [weak self, weak doc] in
			guard let self, let doc else { return }
			let project = doc.project
			if let url = doc.url { closedFiles.append(url) }
			documents.removeAll { $0 === doc }
			guard let project else { return watchLooseFiles() }
			lastClosed = Session.Window(project: project.url.path, file: doc.url?.path)
			// The last tab of a project closes the project (stops watching its files).
			guard !documents.contains(where: { $0.project === project }) else { return }
			project.close()
			projects.removeAll { $0 === project }
		}
	}

	private var current: DocumentWindow? {
		(documents.first { $0.window == NSApp.keyWindow } ?? documents.last)?.shell.current
	}

	// MARK: Menu actions

	@objc func newDocument(_ sender: Any?) {
		openWindow(text: "", title: "")
	}

	@objc func openDocument(_ sender: Any?) {
		let panel = NSOpenPanel()
		panel.allowsMultipleSelection = true
		panel.canChooseDirectories = true
		guard panel.runModal() == .OK else { return }
		panel.urls.forEach(open)
	}

	private var folderCompareWindows: [FolderCompareWindow] = []

	/// File › Compare Folders…: two folders one after another.
	@objc func compareFolders(_ sender: Any?) {
		func choose(_ message: String) -> URL? {
			let panel = NSOpenPanel()
			panel.canChooseFiles = false
			panel.canChooseDirectories = true
			panel.message = message
			return panel.runModal() == .OK ? panel.url : nil
		}
		guard let first = choose(Strings.compare.chooseFirstFolder), let second = choose(Strings.compare.chooseSecondFolder) else { return }
		let window = FolderCompareWindow(old: first, new: second)
		window.onClose = { [weak self, weak window] in self?.folderCompareWindows.removeAll { $0 === window } }
		folderCompareWindows.append(window)
	}

	// MARK: Session (macOS setting: Close windows when quitting an application)

	/// System Settings › Desktop & Dock: off = windows are kept (NSQuitAlwaysKeepsWindows).
	/// Settings › General › Reopen the Last Project, on unless switched off.
	private var keepWindowsSetting: Bool { UserDefaults.standard.object(forKey: Self.reopenKey) as? Bool ?? true }
	static let reopenKey = "reopenLastProject"
	/// The project whose window closed last, reopened when no window is left at quit.
	private var lastClosed: Session.Window?
	/// Quit and Keep Windows / Quit and Close All Windows (⌥⌘Q) turns the setting around once.
	private var invertKeepWindows = false

	/// Quits keeping the windows and opens a new instance (Settings › General › Language).
	private var restarting = false

	func restart() {
		restarting = true
		NSApp.terminate(nil)
		restarting = false // quitting was cancelled
	}

	@objc func quitTogglingKeepWindows(_ sender: Any?) {
		invertKeepWindows = true
		NSApp.terminate(sender)
		invertKeepWindows = false // quitting was cancelled
	}

	func applicationWillTerminate(_ notification: Notification) {
		guard !utilityMode else { return }
		FileDocument.flushBackups() // saved or discarded documents have removed theirs
		for project in projects { project.debugger.terminate() }
		let windows = WorkspaceWindow.inTabOrder(documents).compactMap { doc -> Session.Window? in
			guard doc.project != nil || doc.url != nil else { return nil } // untitled windows are not kept
			return Session.Window(project: doc.project?.url.path, file: doc.url?.path)
		}
		let front = current.flatMap { $0.url?.path ?? $0.project?.url.path }
		// Closing the last window quits the application, its project is still the one to come back to.
		let reopened = windows.isEmpty ? lastClosed.map { [$0] } ?? [] : windows
		try? Session(windows: reopened, front: front, restore: restarting || AppUpdates.updater.isRestarting || keepWindowsSetting != invertKeepWindows).save()
		if restarting {
			AppUpdates.updater.installOnQuit() // the new instance must not start while the app is replaced
			let open = Process()
			open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
			open.arguments = ["-n", Bundle.main.bundlePath]
			try? open.run()
		}
	}

	// MARK: Crash recovery

	/// Puts text backed up before a crash back into editors (unsaved), a file that no longer
	/// exists gets an untitled window. Returns how many documents got text back.
	private func recover(from store: BackupStore) -> Int {
		var count = 0
		for backup in store.all() {
			var doc: FileDocument?
			if let path = backup.path, FileManager.default.fileExists(atPath: path) {
				let url = URL(fileURLWithPath: path)
				open(url)
				doc = FileDocument.document(for: url)
			}
			if doc == nil {
				openWindow(text: "", title: "")
				doc = documents.last?.document
			}
			FileDocument.backups = store // the recovered text is backed up again under its new id
			doc?.recover(backup.text)
			FileDocument.backups = nil
			if doc?.isEdited == true { count += 1 }
			store.remove(backup.id)
		}
		return count
	}

	private func tellRecovered(_ count: Int) {
		let alert = NSAlert()
		alert.messageText = Strings.app.recoveredFiles(count: count)
		alert.informativeText = Strings.app.recoveredInfo
		if let window = current?.window { alert.beginSheetModal(for: window) } else { alert.runModal() }
	}

	/// Reopens projects and files in their order. The window that was in front comes last.
	private func restore(_ session: Session) {
		for window in session.windows {
			if let project = window.project { openProject(URL(fileURLWithPath: project)) }
			// A file deleted since the last run is skipped without an alert at launch.
			if let file = window.file, FileManager.default.fileExists(atPath: file) { open(URL(fileURLWithPath: file)) }
		}
		if let front = session.front, FileManager.default.fileExists(atPath: front) { open(URL(fileURLWithPath: front)) }
	}

	/// Window › Welcome to MinorIDE. Also at launch with nothing to open.
	private var cloneSheet: CloneSheet?

	/// File › Clone Git Repository… and the welcome window's button.
	@objc func cloneRepository(_ sender: Any?) {
		if NSApp.keyWindow == nil { showWelcome(nil) }
		guard cloneSheet == nil, let window = NSApp.keyWindow ?? NSApp.windows.first(where: \.isVisible) else { return }
		let sheet = CloneSheet()
		cloneSheet = sheet
		sheet.begin(on: window, distrust: { [weak self] folder in try self?.distrust(folder) }, onDone: { [weak self] folder in
			self?.open(folder)
		})
		cloneObserver = NotificationCenter.default.addObserver(forName: NSWindow.didEndSheetNotification, object: window, queue: .main) { [weak self] _ in
			MainActor.assumeIsolated {
				guard let self else { return }
				self.cloneSheet = nil
				if let observer = self.cloneObserver { NotificationCenter.default.removeObserver(observer) }
				self.cloneObserver = nil
			}
		}
	}

	private var cloneObserver: NSObjectProtocol?

	/// A clone starts in Restricted Mode, even where a trusted folder of the same path was before.
	private func distrust(_ folder: URL) throws {
		try ProjectTrust().forget(folder)
		for project in projects where project.isTrusted && ProjectTrust.covers(folder, project.url) {
			try project.setTrusted(false)
		}
	}

	@objc func showWelcome(_ sender: Any?) {
		WelcomeWindow.shared.target = self
		WelcomeWindow.shared.show()
	}

	/// Dock icon clicked with no window open.
	func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
		if !flag && !utilityMode { showWelcome(nil) }
		return false
	}

	@objc func openRecent(_ sender: NSMenuItem) {
		if let url = sender.representedObject as? URL { open(url) }
	}

	@objc func saveDocument(_ sender: Any?) {
		guard let window = current else { return }
		let wasUntitled = window.url == nil
		window.formatAndSave { [weak self] saved in
			if saved, wasUntitled { self?.watchLooseFiles() }
		}
	}

	@objc func saveDocumentAs(_ sender: Any?) {
		if current?.saveAs() == true { watchLooseFiles() }
	}

	@objc func setLineEnding(_ sender: NSMenuItem) {
		if let eol = sender.representedObject as? String, let value = LineEnding(rawValue: eol) {
			current?.setLineEnding(value)
		}
	}

	/// Tag 0 = tabs, otherwise the number of spaces.
	@objc func setIndent(_ sender: NSMenuItem) {
		guard let doc = current else { return }
		doc.setIndent(style: sender.tag == 0 ? .tab : .space, size: sender.tag == 0 ? doc.format.indentSize : sender.tag)
	}

	@objc func setTabWidth(_ sender: NSMenuItem) { current?.setTabWidth(sender.tag) }

	@objc func showSettings(_ sender: Any?) { SettingsWindow.shared.show() }

	/// Opens the user settings file, creating a template on first use (Settings window).
	@objc func openUserSettings(_ sender: Any?) {
		let url = SettingsFile.userURL
		if !FileManager.default.fileExists(atPath: url.path) {
			try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
			try? Data(SettingsFile.template.utf8).write(to: url)
		}
		open(url)
	}

	@objc func toggleSecureKeyboardEntry(_ sender: Any?) { SecureKeyboardEntry.isEnabled.toggle() }

	func validateMenuItem(_ item: NSMenuItem) -> Bool {
		if item.action == #selector(reopenClosedTab(_:)) { return !closedFiles.isEmpty }
		if item.action == #selector(toggleSecureKeyboardEntry(_:)) {
			item.state = SecureKeyboardEntry.isEnabled ? .on : .off
			return true
		}
		if item.action == #selector(toggleWrapLines(_:)) {
			item.state = EditorView.wrapsLines ? .on : .off
			return true
		}
		if item.action == #selector(toggleInlayHints(_:)) {
			item.state = EditorView.showsInlayHints ? .on : .off
			return true
		}
		if item.action == #selector(toggleBlameColumn(_:)) {
			item.state = EditorView.showsBlameColumn ? .on : .off
			return true
		}
		if item.action == #selector(quitTogglingKeepWindows(_:)) {
			item.title = keepWindowsSetting ? Strings.app.quitCloseAllWindows : Strings.menu.quitAndKeepWindows
			return true
		}
		let needsDocument: Set<Selector?> = [#selector(saveDocument(_:)), #selector(saveDocumentAs(_:)),
		                                    #selector(setLineEnding(_:)), #selector(setIndent(_:)), #selector(setTabWidth(_:))]
		guard let doc = current else { return !needsDocument.contains(item.action) }
		switch item.action {
		case #selector(setLineEnding(_:)):
			item.state = (item.representedObject as? String) == doc.format.lineEnding.rawValue && !doc.mixedLineEndings ? .on : .off
		case #selector(setIndent(_:)):
			let tabs = doc.format.indentStyle == .tab
			item.state = (item.tag == 0 && tabs) || (!tabs && item.tag == doc.format.indentSize) ? .on : .off
		case #selector(setTabWidth(_:)):
			item.state = item.tag == doc.format.tabWidth ? .on : .off
		default: break
		}
		return true
	}

	// MARK: Finder, Dock and quitting

	/// Files dropped on the Dock icon or opened from Finder ("Open With").
	func application(_ application: NSApplication, open urls: [URL]) {
		guard !utilityMode else { return }
		// A link or another scheme has no file to open. Xcode passes `-NSDocumentRevisionsDebugMode YES`,
		// which AppKit reads as two files that do not exist.
		urls.filter { $0.isFileURL && FileManager.default.fileExists(atPath: $0.path) }.forEach(open)
	}

	/// Asks about unsaved documents one by one, each as a sheet on its window.
	func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
		let edited = documents.filter { window in window.documents.contains(where: \.isEdited) }
		guard !utilityMode, !edited.isEmpty || !notUploaded.isEmpty else { return .terminateNow } // snapshot windows are scratch
		askedOnQuit = edited.flatMap { $0.documents.filter(\.isEdited) }
		confirmNext(edited[...])
		return .terminateLater
	}

	/// Open files of servers with saved changes the server does not have, each with a window showing it.
	private var notUploaded: [(doc: FileDocument, window: DocumentWindow)] {
		var seen: [FileDocument] = []
		return documents.flatMap { window in window.documents.map { ($0, window) } }.filter { doc, window in
			guard window.project?.remoteFiles.hasChanges(doc) == true, !seen.contains(where: { $0 === doc }) else { return false }
			seen.append(doc)
			return true
		}
	}

	/// Edited files the quit asks about one by one, for a file of a server that includes the upload.
	private var askedOnQuit: [FileDocument] = []

	/// Asks once about all of them. True when the application may quit.
	func confirmUploads(_ completion: @escaping (Bool) -> Void) {
		let waiting = notUploaded.filter { item in !askedOnQuit.contains { $0 === item.doc } }
		askedOnQuit = []
		guard let window = waiting.first?.window else { return completion(true) }
		window.show()
		let alert = NSAlert()
		alert.messageText = Strings.server.quitQuestion
		let names = waiting.compactMap { $0.doc.url?.lastPathComponent }
		alert.informativeText = names.prefix(10).joined(separator: "\n") + (names.count > 10 ? "\n…" : "") + "\n\n" + Strings.server.uploadLaterInfo
		alert.addButton(withTitle: Strings.server.uploadAndQuit)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.addButton(withTitle: Strings.server.uploadLater)
		alert.beginSheetModal(for: window.window) { response in
			MainActor.assumeIsolated {
				guard response == .alertFirstButtonReturn else { return completion(response == .alertThirdButtonReturn) }
				Task {
					for (doc, window) in waiting {
						window.show()
						guard await window.project?.remoteFiles.upload(doc, in: window) == true else { return completion(false) }
					}
					completion(true)
				}
			}
		}
	}

	/// Each window asks about its edited files, a file shown in several windows is asked once
	/// (Don't Save clears its edited flag, Save saves it).
	private func confirmNext(_ remaining: ArraySlice<DocumentWindow>) {
		guard let doc = remaining.first else { return confirmUploads { NSApp.reply(toApplicationShouldTerminate: $0) } }
		guard doc.documents.contains(where: \.isEdited) else { return confirmNext(remaining.dropFirst()) }
		doc.show()
		doc.confirmEdited { [weak self] ok in
			if ok {
				self?.confirmNext(remaining.dropFirst())
			} else {
				NSApp.reply(toApplicationShouldTerminate: false)
			}
		}
	}
}
