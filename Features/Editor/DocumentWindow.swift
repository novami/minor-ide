import AppKit
import MinorUI
import SwiftUI

/// One tab of a window: one or two panes (split), each showing a file. The window title, saving and
/// the Format menu follow the focused pane. The tab in front is the delegate of the window.
@MainActor
final class DocumentWindow: NSObject, NSWindowDelegate, NSMenuItemValidation {
	/// The window around the tab, with everything its tabs share.
	let shell: WorkspaceWindow
	var window: EditorWindow { shell.window }
	/// The folder this tab belongs to.
	var project: Project? { shell.project }
	var isInFront: Bool { shell.current === self }
	/// What the window shows of this tab: the find bar and the editor.
	let view: NSStackView
	/// Panes in the order of the split view. At least one.
	var panes: [EditorPane]
	let editorSplit = NSSplitView()
	let find: FindController
	/// Built when first shown.
	private var findBar: FindBar?
	var findBarView: FindBar { findBar ?? makeFindBar() }
	var isFindBarShown: Bool { findBar.map { !$0.isHidden } ?? false }
	/// The header of an SQL file: connection, Run and Stop, and how the last statement ended.
	private var sqlBar: SQLConsoleBar?
	private(set) var tabTitle = ""
	private(set) var windowTitle = ""
	/// After the tab closed.
	var onClosed: (() -> Void)?

	private var compareWindow: CompareWindow?
	var gitHistoryWindow: GitHistoryWindow?
	var gitBlameWindow: GitBlameWindow?
	private var historyWindow: LocalHistoryWindow?
	private var deletedFilesWindow: DeletedFilesWindow?
	weak var quickOpen: QuickOpenPanel?

	/// The first pane's editor. `splitEditor` is the second pane's.
	var editor: EditorView { panes[0].editor }
	var splitEditor: EditorView? { panes.count > 1 ? panes[1].editor : nil }
	var focusedPane: EditorPane { panes.first { $0.editor === find.editor } ?? panes[0] }
	/// The file of the focused pane.
	var document: FileDocument { focusedPane.document }
	var url: URL? { document.url }
	var format: FormatSettings { document.format }
	var mixedLineEndings: Bool { document.mixedLineEndings }
	/// Files shown in this window, each once.
	var documents: [FileDocument] {
		panes.reduce(into: []) { list, pane in if !list.contains(where: { $0 === pane.document }) { list.append(pane.document) } }
	}

	func pane(showing url: URL) -> EditorPane? {
		panes.first { $0.document.url?.standardizedFileURL == url.standardizedFileURL }
	}
	/// Any file of the tab has unsaved changes.
	var isEdited: Bool { panes.contains { $0.document.isEdited } }

	convenience init(text: String, project: Project? = nil) {
		self.init(document: FileDocument(text: text), project: project)
	}

	/// In a window of its own, or as the next tab of `shell`.
	init(document: FileDocument, project: Project? = nil, in shell: WorkspaceWindow? = nil) {
		self.shell = shell ?? WorkspaceWindow(project: project)
		let first = EditorPane(document: document, font: Self.editorFont)
		panes = [first]
		editorSplit.dividerStyle = .thin
		editorSplit.isVertical = true
		editorSplit.addSubview(first.view)
		find = FindController(editor: first.editor)
		view = NSStackView(views: [editorSplit])
		view.orientation = .vertical
		view.spacing = 0
		view.alignment = .width
		view.distribution = .fill
		editorSplit.setContentHuggingPriority(.defaultLow, for: .vertical)
		// A split view has no width of its own; .width alignment alone leaves it at zero.
		editorSplit.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true
		super.init()
		configure(first)
		NotificationCenter.default.addObserver(self, selector: #selector(documentStateChanged(_:)),
		                                       name: FileDocument.stateDidChange, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(remoteFilesChanged(_:)), name: .remoteFilesDidChange, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(documentReplaced(_:)),
		                                       name: FileDocument.didReplace, object: nil)
#if DEBUG
		if ProcessInfo.processInfo.environment["MINORIDE_LATENCY"] == "1" {
			let monitor = LatencyMonitor(view: first.editor)
			monitor.onFrame = { [weak monitor] _ in
				guard let frames = monitor?.frames, frames.count % 100 == 0 else { return }
				let last = frames.suffix(100).sorted()
				print(String(format: "key to frame (last 100): p50 %.2f ms, p99 %.2f ms, max %.2f ms",
				             last[50] * 1000, last[98] * 1000, last[99] * 1000))
			}
			first.editor.latencyMonitor = monitor
		}
#endif
		first.editor.updateSize()
		updateTitle()
		self.project?.onTrustChange.append { [weak self] in
			guard self?.project?.isTrusted == false else { return }
			self?.gitHistoryWindow?.window.close()
			self?.gitBlameWindow?.window.close()
		}
		self.shell.add(self)
	}

	static func openHelp(anchor: String) {
		guard let book = Bundle.main.object(forInfoDictionaryKey: "CFBundleHelpBookName") as? String else { return }
		NSHelpManager.shared.openHelpAnchor(anchor, inBook: book)
	}

	/// File › Trust Project… asks first. Restrict Project applies at once (the safe direction).
	@objc func toggleProjectTrust(_ sender: Any?) {
		guard let project else { return }
		if project.isTrusted {
			setTrust(false, project)
			return
		}
		let alert = NSAlert()
		alert.messageText = Strings.window.trustQuestion(project: project.name)
		alert.informativeText = Strings.window.trustInfo
		alert.addButton(withTitle: Strings.window.trust)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { [weak self] response in
			guard response == .alertFirstButtonReturn else { return }
			self?.setTrust(true, project)
		}
	}

	private func setTrust(_ trusted: Bool, _ project: Project) {
		do {
			try project.setTrusted(trusted)
		} catch {
			NSAlert(error: error).beginSheetModal(for: window)
		}
	}

	/// Another document was saved over this window's file: its panes show that document.
	@objc private func documentReplaced(_ notification: Notification) {
		guard let old = notification.object as? FileDocument,
		      let new = notification.userInfo?[FileDocument.replacementKey] as? FileDocument else { return }
		for pane in panes where pane.document === old { replacePane(pane, with: new) }
	}

	/// Selects the focused pane's file in the project tree.
	func revealInSidebar() {
		if isInFront, let url { shell.sidebar?.reveal(url) }
	}

	static var editorFont: NSFont { EditorView.editorFont }

	/// Title, edited dot and disk bars follow the files of the panes.
	@objc private func documentStateChanged(_ notification: Notification) {
		guard let doc = notification.object as? FileDocument, panes.contains(where: { $0.document === doc }) else { return }
		for pane in panes where pane.document === doc {
			updateBanner(pane)
			updateRemoteBar(pane)
		}
		updateTitle()
	}

	/// Brings the tab and its window to front.
	func show(after previous: NSWindow? = nil, restoring: Bool = false) {
		shell.select(self)
		shell.show(after: previous, restoring: restoring)
		window.makeFirstResponder(find.editor)
		// A project opened without a file: ready to type in the terminal.
		if url == nil, shell.tabs.count == 1 { shell.focusTerminal() }
	}

	/// Moves the focus to the pane showing `url`.
	func focus(_ url: URL) {
		if let pane = pane(showing: url) { window.makeFirstResponder(pane.editor) }
	}

	/// The tab came to the front of its window.
	func didEnter() {
		documents.forEach { $0.checkDisk() }
		updateTitle()
		revealInSidebar()
		project?.outline.show(document)
		if let url { project?.noteOpened(url) }
	}

	/// Another tab is about to take its place.
	func willLeave() {
		for pane in panes {
			pane.completion?.close()
			pane.signatureHelp?.close()
			pane.hover?.close()
		}
		(NSApp.delegate as? AppDelegate)?.autoSave(self)
	}

	/// Right-click menu of the editor (AppKit adds Services for the selection).
	static func contextMenu(for editor: EditorView) -> NSMenu {
		let menu = NSMenu()
		let word = editor.rope.string(in: editor.lookUpRange).trimmingCharacters(in: .whitespacesAndNewlines)
		if !word.isEmpty, word.count <= 40, !word.contains("\n") {
			menu.item(Strings.window.lookUp(word: word), #selector(EditorView.lookUpSelection(_:)))
			menu.addItem(.separator())
		}
		if (editor.window?.delegate as? DocumentWindow)?.project != nil {
			menu.item(Strings.menu.jumpToDefinition, #selector(DocumentWindow.jumpToDefinition(_:)))
			menu.item(Strings.menu.findUsages, #selector(DocumentWindow.findUsages(_:)))
			menu.item(Strings.menu.quickActions, #selector(DocumentWindow.showQuickActions(_:)))
			menu.item(Strings.codeActions.rename.withEllipsis, #selector(DocumentWindow.renameSymbol(_:)))
			menu.item(Strings.menu.formatCode, #selector(DocumentWindow.formatCode(_:)))
			if (editor.window?.delegate as? DocumentWindow)?.canRunSQL == true {
				menu.item(Strings.database.runStatement, #selector(DocumentWindow.runSQLStatement(_:)))
				menu.item(Strings.plan.title.titleCased, #selector(DocumentWindow.explainSQLStatement(_:)))
			}
			menu.addItem(.separator())
		}
		menu.item(Strings.common.cut, #selector(NSText.cut(_:)))
		menu.item(Strings.common.copy, #selector(NSText.copy(_:)))
		menu.item(Strings.common.paste, #selector(NSText.paste(_:)))
		menu.addItem(.separator())
		menu.item(Strings.menu.commentSelection, #selector(EditorView.toggleComment(_:)))
		menu.item(Strings.common.find.withEllipsis, #selector(DocumentWindow.showFind(_:)))
		menu.addItem(.separator())
		let speech = menu.item(Strings.window.speech, nil)
		speech.submenu = NSMenu(title: Strings.window.speech)
		speech.menuOrEmpty.item(Strings.window.startSpeaking, #selector(EditorView.startSpeaking(_:)))
		speech.menuOrEmpty.item(Strings.window.stopSpeaking, #selector(EditorView.stopSpeaking(_:)))
		MenuIcons.apply(to: menu)
		return menu
	}

	// MARK: Changes on disk

	func windowDidBecomeKey(_ notification: Notification) {
		shell.becameKey()
		documents.forEach { $0.checkDisk() }
		if let url { project?.noteOpened(url) }
	}

	func windowDidResignKey(_ notification: Notification) { shell.updateBranchButton() }

	/// Shows the pane's bar when its file changed or vanished on disk while it has unsaved changes.
	func updateBanner(_ pane: EditorPane) {
		let doc = pane.document
		guard doc.diskNotice != pane.shownNotice else { return }
		pane.shownNotice = doc.diskNotice
		switch doc.diskNotice {
		case nil: pane.banner.isHidden = true
		case .deleted:
			pane.banner.show(Strings.window.fileDeleted, [(Strings.common.ok, { doc.dismissDiskNotice() }, true)])
		case .changed:
			pane.banner.show(Strings.window.fileChanged, [
				(Strings.window.reload, { doc.reload() }, true),
				(Strings.window.keepMine, { doc.keepMine() }, true),
				(Strings.window.compare, { [weak self] in self?.compareWithDisk(doc) }, false),
			])
		}
	}

	/// File › Local History…: saved versions of the focused file.
	@objc func showLocalHistory(_ sender: Any?) {
		guard let url = document.url else { return NSSound.beep() }
		showHistory(of: url) { [document, project] in LocalHistoryWindow(document: document, project: project) }
	}

	/// File › Local History of Project…: the changes of several files.
	@objc func showProjectHistory(_ sender: Any?) {
		if let folder = project?.url { showHistory(ofFolder: folder) }
	}

	/// The changes of several files that concern the folder.
	func showHistory(ofFolder folder: URL) {
		showHistory(of: folder) { [project] in LocalHistoryWindow(folder: folder, project: project) }
	}

	private func showHistory(of place: URL, _ make: () -> LocalHistoryWindow?) {
		if let historyWindow, historyWindow.place.stablePath == place.stablePath { return historyWindow.window.makeKeyAndOrderFront(nil) }
		historyWindow?.window.close()
		guard let history = make() else { return }
		history.onClose = { [weak self] in self?.historyWindow = nil }
		historyWindow = history
	}

	@objc func showDeletedFiles(_ sender: Any?) {
		guard let folder = project?.root.url else { return }
		deletedFilesWindow?.window.close()
		let deleted = DeletedFilesWindow(folder: folder)
		deleted.onClose = { [weak self] in self?.deletedFilesWindow = nil }
		deleted.onRestored = { url in (NSApp.delegate as? AppDelegate)?.open(url) }
		deletedFilesWindow = deleted
	}

	/// Diff of the file on disk against the editor's text, in its own window.
	func compareWithDisk(_ doc: FileDocument) {
		guard let url = doc.url, let disk = doc.diskText() else { return }
		let name = url.lastPathComponent
		present(CompareWindow(title: name, old: disk, new: doc.text.rope.string,
		                      oldLabel: Strings.window.onDisk(name: name), newLabel: Strings.common.inEditor(name: name),
		                      onRevert: CompareSources.editorRevert(doc)))
	}

	@objc func compareWithFile(_ sender: Any?) {
		guard document.url != nil else { return }
		let panel = NSOpenPanel()
		panel.canChooseDirectories = false
		panel.allowsMultipleSelection = false
		panel.beginSheetModal(for: window) { [weak self] result in
			guard result == .OK, let self, let url = panel.url, let compare = CompareSources.compare(self.document, withFile: url) else { return }
			self.present(compare)
		}
	}

	@objc func compareWithBranch(_ sender: Any?) {
		guard gitFileURL != nil else { return }
		CompareSources.compare(document, withBranchIn: window) { [weak self] in self?.present($0) }
	}

	private func present(_ compare: CompareWindow) {
		compare.onClose = { [weak self] in self?.compareWindow = nil }
		compareWindow?.window.close()
		compareWindow = compare
	}

	// MARK: Format changes (Format menu, the focused pane's file)

	func setLineEnding(_ eol: LineEnding) { document.setLineEnding(eol) }

	func setIndent(style: IndentStyle, size: Int) {
		var format = document.format
		format.indentStyle = style
		format.indentSize = size
		guard style != document.format.indentStyle || (style == .space && size != document.format.indentSize) else { return }
		let doc = document, editor = find.editor
		let old = editor.textIndentation
		let apply = {
			doc.formatChosenByUser = true
			doc.format = format
		}
		// A file is never left indented in two ways: all of it follows, or nothing changes.
		guard !doc.text.isReadOnly, !editor.indentationEdits(from: old, to: format).isEmpty else { return apply() }
		let alert = NSAlert()
		alert.messageText = Strings.format.reformatQuestion
		alert.informativeText = Strings.format.reformatDetail
		alert.addButton(withTitle: Strings.format.reformat)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { response in
			guard response == .alertFirstButtonReturn else { return }
			apply()
			editor.applyIndentation(from: old, to: format)
		}
	}

	func setTabWidth(_ width: Int) {
		document.formatChosenByUser = true
		document.format.tabWidth = width
	}

	// MARK: Find (Edit › Find. The window delegate is in the responder chain of the editor and the bar)

	private func makeFindBar() -> FindBar {
		let bar = FindBar(controller: find)
		bar.isHidden = true
		bar.setContentHuggingPriority(.required, for: .vertical)
		bar.onClose = { [weak self] in self?.hideFindBar() }
		view.insertArrangedSubview(bar, at: 0)
		findBar = bar
		return bar
	}

	func showFindBar(replace: Bool) {
		if find.query.text.isEmpty, let text = FindPasteboard.read() { find.query.text = text }
		let findBar = findBarView
		let opening = findBar.isHidden
		findBar.isHidden = false
		findBar.showsReplace = replace
		find.showsHighlights = true
		if opening { find.refresh() }
		findBar.syncFromController()
		window.makeFirstResponder(findBar.findField)
		findBar.findField.currentEditor()?.selectAll(nil)
	}

	func hideFindBar() {
		findBar?.isHidden = true
		find.showsHighlights = false
		window.makeFirstResponder(find.editor)
	}

	/// The terminal that has the keyboard focus (or its find field), find commands go to it.
	private var findingTerminal: TerminalView? {
		var view = window.firstResponder as? NSView
		while let v = view {
			if let terminal = v as? TerminalView { return terminal }
			view = v.superview
		}
		return nil
	}

	@objc func showFind(_ sender: Any?) {
		if let terminal = findingTerminal { terminal.showFind() } else { showFindBar(replace: false) }
	}

	@objc func showFindAndReplace(_ sender: Any?) {
		if let terminal = findingTerminal { terminal.showFind() } else { showFindBar(replace: true) }
	}

	@objc func findNextMatch(_ sender: Any?) {
		if let terminal = findingTerminal { terminal.step(forward: true) } else { findAgain(forward: true) }
	}

	@objc func findPreviousMatch(_ sender: Any?) {
		if let terminal = findingTerminal { terminal.step(forward: false) } else { findAgain(forward: false) }
	}

	private func findAgain(forward: Bool) {
		if let text = FindPasteboard.read(), !isFindBarShown, text != find.query.text {
			find.query.text = text // another app changed the shared query
		}
		guard !find.query.text.isEmpty else { return showFindBar(replace: false) }
		if find.matches.isEmpty && find.error == nil { find.refresh() }
		Task { await find.findNext(forward: forward) }
	}

	@objc func useSelectionForFind(_ sender: Any?) {
		find.useSelection()
		FindPasteboard.write(find.query.text)
		findBar?.syncFromController()
	}

	@objc func useSelectionForReplace(_ sender: Any?) {
		let s = find.editor.selections.primary
		guard !s.isEmpty else { return }
		find.replacement = find.editor.rope.string(in: s.range)
		findBar?.syncFromController()
	}

	// MARK: Saving

	@discardableResult
	func save() -> Bool { save(document) }

	/// Save (⌘S) of a file whose settings ask for format on save: formats it first when it can
	/// (waiting at most 2 s for a language server, 10 s for a PHP tool), then saves that file
	/// and calls `done` with whether it was written.
	func formatAndSave(_ done: @escaping @MainActor (Bool) -> Void) {
		let pane = focusedPane, doc = pane.document
		guard doc.url != nil, doc.format.formatOnSave, let actions = pane.codeActions, actions.canFormat else { return done(save(doc)) }
		let wasEdited = doc.isEdited
		Task {
			try? await actions.formatForSave()
			// Changes given up while formatting are not written.
			guard !wasEdited || doc.isEdited else { return }
			done(save(doc))
		}
	}

	@discardableResult
	func saveAs() -> Bool { saveAs(document) }

	private func save(_ doc: FileDocument) -> Bool {
		guard let url = doc.url else { return saveAs(doc) }
		return write(doc, to: url)
	}

	private func saveAs(_ doc: FileDocument) -> Bool {
		let panel = NSSavePanel()
		panel.nameFieldStringValue = doc.url?.lastPathComponent ?? Strings.window.untitled
		if let dir = doc.url?.deletingLastPathComponent() { panel.directoryURL = dir }
		guard panel.runModal() == .OK, let chosen = panel.url else { return false }
		// One model per file: the open document of that path gives way to this one.
		if let other = FileDocument.document(for: chosen), other !== doc, other.isEdited {
			let alert = NSAlert()
			alert.messageText = Strings.window.replaceUnsavedQuestion(name: chosen.lastPathComponent)
			alert.informativeText = Strings.window.unsavedChangesLost
			alert.addButton(withTitle: Strings.common.replace)
			alert.addButton(withTitle: Strings.common.cancel)
			guard alert.runModal() == .alertFirstButtonReturn else { return false }
		}
		return write(doc, to: chosen)
	}

	func write(_ doc: FileDocument, to url: URL) -> Bool {
		if let char = TextFile.firstUnencodable(doc.text.rope.string, charset: doc.format.charset) {
			askToSaveAsUTF8(doc, to: url, char: char)
			return false // the sheet saves (or not) when answered
		}
		do {
			try doc.write(to: url)
			if RemoteCopy(at: url) == nil { NSDocumentController.shared.noteNewRecentDocumentURL(url) }
			return true
		} catch {
			NSAlert(error: error).beginSheetModal(for: window)
			return false
		}
	}

	/// The text has characters the file's charset cannot store: saving would turn them into
	/// "?", so offer UTF-8 instead.
	private func askToSaveAsUTF8(_ doc: FileDocument, to url: URL, char: Character) {
		let alert = NSAlert()
		let charset = doc.format.charset.rawValue.uppercased()
		alert.messageText = Strings.window.unsupportedCharacters(name: url.lastPathComponent, encoding: charset, character: String(char))
		alert.informativeText = Strings.window.unsupportedCharactersInfo(encoding: charset)
		alert.addButton(withTitle: Strings.window.saveAsUTF8)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { [weak self] response in
			MainActor.assumeIsolated {
				guard response == .alertFirstButtonReturn, let self else { return }
				doc.format.charset = .utf8
				_ = self.write(doc, to: url)
			}
		}
	}

	@objc func renameProject(_ sender: Any?) {
		guard let project else { return }
		let alert = NSAlert()
		alert.messageText = Strings.window.renameProject
		alert.informativeText = Strings.window.renameProjectInfo
		let field = NSTextField(string: project.name)
		field.frame = NSRect(x: 0, y: 0, width: 360, height: 24)
		alert.accessoryView = field
		alert.addButton(withTitle: Strings.common.ok)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = field
		alert.beginSheetModal(for: window) { [weak self] response in
			guard response == .alertFirstButtonReturn else { return }
			project.rename(field.stringValue)
			self?.shell.tabs.forEach { $0.updateTitle() }
		}
	}

	private func updateSQLBar(_ show: Bool) {
		if show, sqlBar == nil, let project {
			let bar = SQLConsoleBar(query: project.query)
			sqlBar = bar
			view.insertArrangedSubview(bar, at: 0)
		}
		sqlBar?.isHidden = !show
	}

	/// Title and tab follow the focused pane's file. Its format is in the status bar.
	func updateTitle() {
		let doc = document
		let isSQL = project != nil && doc.text.language?.name == SyntaxLanguage.sql.name
		let isConsole = isSQL && doc.url == nil
		let name = isConsole ? Strings.database.sqlConsole : doc.url?.lastPathComponent ?? project?.name ?? Strings.window.untitled
		updateSQLBar(isSQL)
		// Only the Dock menu, the Window menu and Mission Control show this, to tell projects apart.
		windowTitle = project.map { doc.url == nil && !isConsole ? $0.name : "\($0.name) — \(name)" } ?? name
		tabTitle = isConsole ? name : project.map { doc.url == nil ? $0.name : name } ?? name
		shell.updateTitle()
	}

	// MARK: Closing

	/// An edited file asks before it closes with its last editor.
	func needsConfirm(_ doc: FileDocument, closing editors: [EditorView]) -> Bool {
		(doc.isEdited || project?.remoteFiles.hasChanges(doc) == true) && doc.text.views.allSatisfy { view in editors.contains { $0 === view } }
	}

	/// HIG save dialog as a sheet: Save (default) / Cancel / Don't Save. Completion gets true
	/// when the file may close.
	func confirmSave(_ doc: FileDocument, _ completion: @escaping (Bool) -> Void) {
		shell.select(self)
		if let url = doc.url { focus(url) }
		if project?.remoteFiles.copy(of: doc) != nil { return confirmUpload(doc, completion) }
		let alert = NSAlert()
		alert.messageText = Strings.window.saveChangesQuestion(name: doc.url?.lastPathComponent ?? Strings.window.untitled)
		alert.informativeText = Strings.window.changesLostIfNotSaved
		alert.addButton(withTitle: Strings.common.save)
		alert.addButton(withTitle: Strings.common.cancel)
		let dontSave = alert.addButton(withTitle: Strings.window.dontSave)
		dontSave.keyEquivalent = "d"
		dontSave.keyEquivalentModifierMask = .command
		alert.beginSheetModal(for: window) { [weak self] response in
			MainActor.assumeIsolated {
				guard let self else { return completion(false) }
				switch response {
				case .alertFirstButtonReturn: completion(self.save(doc))
				case .alertThirdButtonReturn:
					doc.discardChanges()
					completion(true)
				default: completion(false)
				}
			}
		}
	}

	/// Asks about each edited file no other window shows, true when the window may close.
	func confirmClose(_ completion: @escaping (Bool) -> Void) {
		let editors = panes.map(\.editor)
		confirmEach(documents.filter { needsConfirm($0, closing: editors) }[...], completion)
	}

	/// Asks about every edited file of the window (quitting).
	func confirmEdited(_ completion: @escaping (Bool) -> Void) {
		confirmEach(documents.filter(\.isEdited)[...], completion)
	}

	private func confirmEach(_ docs: ArraySlice<FileDocument>, _ completion: @escaping (Bool) -> Void) {
		guard let doc = docs.first else { return completion(true) }
		confirmSave(doc) { [weak self] ok in
			guard ok, let self else { return completion(false) }
			confirmEach(docs.dropFirst(), completion)
		}
	}

	var asksBeforeClosing: Bool {
		let editors = panes.map(\.editor)
		return documents.contains { needsConfirm($0, closing: editors) }
	}

	func windowShouldClose(_ sender: NSWindow) -> Bool { shell.shouldClose() }
	func windowWillClose(_ notification: Notification) { shell.willClose() }

	/// Editors of a closed tab stop following their files at once (the file may stay open elsewhere).
	func closed() {
		for pane in panes {
			pane.document.text.detach(pane.editor)
			project?.remoteFiles.closed(pane.document)
		}
		NotificationCenter.default.post(name: .fileTabsDidChange, object: nil)
		project?.languageServers.scheduleSync()
		onClosed?()
	}
}
