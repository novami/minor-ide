import AppKit

/// Menu commands of the panels: their sections, SQL, tests, the debugger, Git and searching the project.
extension DocumentWindow {
	@objc func toggleRightPanel(_ sender: Any?) { shell.toggle(\.inspector) }
	@objc func toggleBottomPanel(_ sender: Any?) { shell.toggleBottomPanel() }

	/// View › Panels: the section of the bottom panel with the number in the tag.
	@objc func showBottomSection(_ sender: NSMenuItem) {
		shell.show(section: sender.tag)
		shell.focusBottomSection()
	}

	/// View › Panels: a section of the right panel.
	@objc func showRightSection(_ sender: NSMenuItem) { shell.show(rightSection: sender.tag) }

	/// The Language Servers section of the bottom panel (status bar click).
	func showLanguageServers() {
		shell.show(section: PanelView.languageServersSection)
	}

#if DEBUG
	/// For `--snapshot`: the right panel, shown, with `section` selected.
	func showInspector(section: Int) -> NSView? {
		shell.panels?.inspector.isCollapsed = false
		shell.show(rightSection: section)
		return shell.rightPanel
	}
#endif

	/// The SQL section of the bottom panel.
	func showQueryPanel() {
		shell.show(section: PanelView.querySection)
	}

	/// Database › New SQL Query: an untitled SQL file in a tab of the project.
	@objc func newSQLQuery(_ sender: Any?) {
		guard let project else { return }
		(NSApp.delegate as? AppDelegate)?.newQuery(in: project)
	}

	/// Database › SQL History…
	@objc func showSQLHistory(_ sender: Any?) {
		guard let project else { return }
		if let open = project.historyWindow { return open.window.makeKeyAndOrderFront(nil) }
		let history = SQLHistoryWindow(history: project.databases.history)
		history.onOpen = { [weak project] sql in
			guard let project else { return }
			(NSApp.delegate as? AppDelegate)?.newQuery(in: project, text: sql)
		}
		history.onClose = { [weak project] in project?.historyWindow = nil }
		project.historyWindow = history
	}

	/// Whether a statement can be run: in an SQL file or in a string of PHP.
	var canRunSQL: Bool {
		guard project != nil else { return false }
		return document.text.language?.name == SyntaxLanguage.sql.name || find.editor.isInNamedString(find.editor.caret) && embeddedSQL != nil
	}

	private var embeddedSQL: EmbeddedSQL? {
		let rope = find.editor.rope
		let source = rope.bytes(in: 0..<rope.byteCount)
		if document.text.language?.name == SyntaxLanguage.go.name { return EmbeddedSQL.at(find.editor.caret, inGo: source) }
		return EmbeddedSQL.at(find.editor.caret, in: PHPParser.parse(source))
	}

	/// Database › Run SQL Statement: the selection, else the statement at the cursor.
	@objc func runSQLStatement(_ sender: Any?) { withSQLStatement { $0.run($1) } }

	/// Database › Show Query Plan: how the server would run the same statement.
	@objc func explainSQLStatement(_ sender: Any?) { withSQLStatement { $0.explain($1) } }

	private func withSQLStatement(_ use: @escaping (QueryPanel, String) -> Void) {
		guard let project else { return }
		let editor = find.editor
		let selection = editor.selections.primary
		if [SyntaxLanguage.php.name, SyntaxLanguage.go.name].contains(document.text.language?.name) {
			guard let statement = embeddedSQL else { return NSSound.beep() }
			let source = editor.rope.bytes(in: 0..<editor.rope.byteCount)
			SQLValuesAlert.ask(for: statement, source: source, dialect: project.query.dialect, in: window) { [weak self] sql in
				self?.showQueryPanel()
				use(project.query, sql)
			}
			return
		}
		guard document.text.language?.name == SyntaxLanguage.sql.name else { return }
		let sql = selection.isEmpty ? SQLStatements.statement(in: editor.rope.string, at: editor.caret, dialect: project.query.dialect)
			: editor.rope.string(in: selection.range)
		guard let sql else { return NSSound.beep() }
		showQueryPanel()
		use(project.query, sql)
	}

	@objc func stopSQLQuery(_ sender: Any?) { project?.madeQuery?.stop(sender) }

	private var terminalHasFocus: Bool {
		guard let project else { return false }
		return (window.firstResponder as? NSView)?.isDescendant(of: project.terminal.view) == true
	}

	/// The Tests section of the bottom panel, after a run with failures.
	func showTestResults() {
		let terminalHadFocus = terminalHasFocus
		guard let project = shell.show(section: PanelView.testsSection) else { return }
		// The focus doesn't stay in a hidden view.
		if terminalHadFocus { project.testResults.focus() }
	}

	/// Run › Show Debugger: the Debug section of the bottom panel.
	@objc func showDebugger(_ sender: Any?) {
		showDebugger()
		project?.debugPanel.focus()
	}

	/// The Debug section, with the focus left where it is.
	func showDebugger() {
		let terminalHadFocus = terminalHasFocus
		guard let project = shell.show(section: PanelView.debugSection) else { return }
		// The focus doesn't stay in a hidden view.
		if terminalHadFocus { project.debugPanel.focus() }
	}

	/// Git › Show Changes: the Git section of the bottom panel, with the commit message focused.
	@objc func showGitChanges(_ sender: Any?) {
		guard let project = shell.show(section: PanelView.gitSection) else { return }
		project.git.focus()
	}

	/// The Git menu's commands, with the panel shown for their progress and messages.
	@objc func gitFetch(_ sender: Any?) { withGitPanel { $0.fetch(sender) } }
	@objc func gitPull(_ sender: Any?) { withGitPanel { $0.pull(sender) } }
	@objc func gitPush(_ sender: Any?) { withGitPanel { $0.push(sender) } }
	@objc func gitPushTo(_ sender: Any?) { withGitPanel { $0.pushTo(sender) } }
	@objc func gitShowRemotes(_ sender: Any?) { withGitPanel { $0.showRemotes(sender) } }
	@objc func gitUploadChanges(_ sender: Any?) { withGitPanel { $0.uploadChanges(sender) } }
	@objc func gitNewBranch(_ sender: Any?) { withGitPanel { $0.newBranch(sender) } }
	@objc func gitCherryPick(_ sender: Any?) { withGitPanel { $0.showCherryPick(sender) } }
	@objc func gitInteractiveRebase(_ sender: Any?) { withGitPanel { $0.showInteractiveRebase(sender) } }
	@objc func gitStash(_ sender: Any?) { withGitPanel { $0.stashChanges(sender) } }
	@objc func gitShowPullRequests(_ sender: Any?) { withGitPanel { $0.showPullRequests() } }
	@objc func gitShowActions(_ sender: Any?) { withGitPanel { $0.showActions() } }
	@objc func gitShowWorktrees(_ sender: Any?) { withGitPanel { $0.showWorktrees() } }
	@objc func gitShowStashes(_ sender: Any?) { withGitPanel { $0.showStashes(sender) } }

	/// The open file when Git may run for it: the project is a trusted repository (`gitHead` is
	/// set only then) and the file lies inside it. A file outside belongs to a repository the
	/// user never trusted, and its config could name programs to run.
	var gitFileURL: URL? {
		guard let project, project.gitHead != nil, let url = document.url, project.containsResolved(url) else { return nil }
		return url
	}

	/// Git › History… and Blame…: of the file open in the editor.
	@objc func showGitHistory(_ sender: Any?) {
		guard let url = gitFileURL else { return }
		gitHistoryWindow?.window.close()
		let history = GitHistoryWindow(file: url)
		history.onClose = { [weak self] in self?.gitHistoryWindow = nil }
		gitHistoryWindow = history
	}

	@objc func showRepositoryHistory(_ sender: Any?) {
		guard let url = gitFileURL else { return }
		gitHistoryWindow?.window.close()
		let history = GitHistoryWindow(file: url, wholeRepository: true, project: project)
		history.onClose = { [weak self] in self?.gitHistoryWindow = nil }
		gitHistoryWindow = history
	}

	@objc func showGitBlame(_ sender: Any?) {
		guard let url = gitFileURL else { return }
		gitBlameWindow?.window.close()
		let blame = GitBlameWindow(file: url)
		blame.onClose = { [weak self] in self?.gitBlameWindow = nil }
		gitBlameWindow = blame
	}

	func withGitPanel(_ command: @escaping (GitPanel) -> Void) {
		guard let git = project?.git else { return }
		showGitChanges(nil)
		git.whenRead { [weak git] in git.map(command) }
	}

	/// View › New Terminal Tab (⌃⇧`): another shell in the bottom panel.
	@objc func newTerminalTab(_ sender: Any?) {
		showTerminal()?.newTab()
	}

	/// Opens the Terminal section of the bottom panel.
	func showTerminal() -> ProjectTerminal? {
		guard let project = shell.show(section: PanelView.terminalSection) else { return nil }
		return project.terminal
	}

	/// Find in Folder… of the sidebar: the Search section limited to `folder` ("" = project).
	func findInProject(folder: String) {
		guard let project = shell.show(section: PanelView.searchSection) else { return }
		project.findInFiles.focus(folder: folder)
	}

	/// Edit › Find › Find in Project… (⇧⌘F): the Search section of the bottom panel, with the
	/// editor's selection as the query.
	@objc func findInProject(_ sender: Any?) {
		guard let project = shell.show(section: PanelView.searchSection) else { return }
		let s = find.editor.selections.primary
		let selection = s.isEmpty ? nil : find.editor.rope.string(in: s.range)
		project.findInFiles.focus(query: selection)
	}

	/// Navigate › Show TODOs: the Search section with the TODO, FIXME, HACK and XXX markers of the project.
	@objc func showTodos(_ sender: Any?) {
		guard let project = shell.show(section: PanelView.searchSection) else { return }
		project.findInFiles.showTodos()
	}
}
