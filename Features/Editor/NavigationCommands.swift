import AppKit
import SwiftUI

/// Menu commands that move through the code and the tabs, and which commands are enabled.
extension DocumentWindow {
	/// Window › Show Next Tab (⌃⇥) and Show Previous Tab (⌃⇧⇥).
	@objc func showNextTab(_ sender: Any?) { shell.selectTab(movedBy: 1) }
	@objc func showPreviousTab(_ sender: Any?) { shell.selectTab(movedBy: -1) }

	@objc func jumpToDefinition(_ sender: Any?) { focusedPane.navigation?.jump(.definition) }
	@objc func jumpToImplementation(_ sender: Any?) { focusedPane.navigation?.jump(.implementation) }
	@objc func jumpToTypeDefinition(_ sender: Any?) { focusedPane.navigation?.jump(.typeDefinition) }
	@objc func findUsages(_ sender: Any?) { focusedPane.navigation?.findUsages() }
	@objc func jumpToCounterpart(_ sender: Any?) { focusedPane.navigation?.jumpToCounterpart() }
	@objc func jumpToTest(_ sender: Any?) { focusedPane.navigation?.jumpToTest() }
	@objc func showDocumentation(_ sender: Any?) { focusedPane.hover?.invoke() }
	@objc func showParameterInfo(_ sender: Any?) { focusedPane.signatureHelp?.invoke() }
	@objc func showQuickActions(_ sender: Any?) { focusedPane.codeActions?.showActions() }
	@objc func renameSymbol(_ sender: Any?) { focusedPane.codeActions?.rename() }
	@objc func extractMethod(_ sender: Any?) { focusedPane.codeActions?.extractMethod() }
	@objc func moveClass(_ sender: Any?) { focusedPane.codeActions?.moveClass() }
	@objc func changeSignature(_ sender: Any?) { focusedPane.codeActions?.changeSignature() }
	@objc func extractVariable(_ sender: Any?) { focusedPane.codeActions?.extractVariable() }
	@objc func extractConstant(_ sender: Any?) { focusedPane.codeActions?.introduce(.constant) }
	@objc func extractProperty(_ sender: Any?) { focusedPane.codeActions?.introduce(.property) }
	@objc func extractParameter(_ sender: Any?) { focusedPane.codeActions?.introduce(.parameter) }
	@objc func inlineSymbol(_ sender: Any?) { focusedPane.codeActions?.inline() }
	/// The last rename or other change of several files, taken back everywhere.
	@objc func undoRefactoring(_ sender: Any?) { revertRefactoring(isRedo: false) }
	@objc func redoRefactoring(_ sender: Any?) { revertRefactoring(isRedo: true) }

	private func revertRefactoring(isRedo: Bool) {
		guard let change = WorkspaceEditor.last(in: project, isRedo: isRedo) else { return NSSound.beep() }
		if let problem = WorkspaceEditor.revert(change, isRedo: isRedo) { WorkspaceEditor.report(problem, in: window) }
	}

	@objc func safeDelete(_ sender: Any?) { focusedPane.codeActions?.safeDelete() }
	@objc func showMarkdownPreview(_ sender: Any?) { MarkdownPreview.show(focusedPane.document, beside: window) }
	@objc func surroundWith(_ sender: Any?) { focusedPane.codeActions?.showSurround() }
	@objc func formatCode(_ sender: Any?) { focusedPane.codeActions?.format() }

	/// Navigate › Next Problem (F2) / Previous Problem (⇧F2) in the focused file, with its message.
	@objc func nextProblem(_ sender: Any?) { goToProblem(forward: true) }
	@objc func previousProblem(_ sender: Any?) { goToProblem(forward: false) }

	private func goToProblem(forward: Bool) {
		let pane = focusedPane
		guard let d = pane.editor.goToDiagnostic(forward: forward) else { return }
		pane.hover?.showProblems(at: d)
	}

	/// Navigate › Go to Line (⌘L): "42" or "42:7".
	@objc func goToLine(_ sender: Any?) {
		let editor = focusedPane.editor
		let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
		field.stringValue = String(editor.rope.line(containing: editor.selections.primary.head) + 1)
		field.setAccessibilityLabel(Strings.menu.goToLine)
		let alert = NSAlert()
		alert.messageText = Strings.menu.goToLine
		alert.accessoryView = field
		alert.addButton(withTitle: Strings.menu.goToLine)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = field
		alert.beginSheetModal(for: window) { [weak self] response in
			guard response == .alertFirstButtonReturn, let self,
			      let offset = Self.offset(of: field.stringValue, in: editor.rope) else { return }
			recordJump()
			editor.reveal(offset..<offset)
			window.makeFirstResponder(editor)
		}
	}

	/// The byte offset of "line" or "line:column" (both from 1), kept inside the text.
	static func offset(of target: String, in rope: Rope) -> Int? {
		let parts = target.split(separator: ":").map { Int($0.trimmingCharacters(in: .whitespaces)) }
		guard let first = parts.first, let line = first else { return nil }
		let index = min(max(line, 1), rope.lineCount) - 1
		let start = rope.offset(ofLine: index)
		let end = index + 1 < rope.lineCount ? rope.offset(ofLine: index + 1) - 1 : rope.byteCount
		let column = parts.count > 1 ? max(parts[1] ?? 1, 1) - 1 : 0
		let units = min(rope.utf16Offset(ofByte: start) + min(column, rope.byteCount), rope.utf16Offset(ofByte: end))
		return rope.byteOffset(ofUTF16: units)
	}

	/// The branch button of the toolbar: the menu of the Git panel.
	func showBranches(from anchor: NSView) {
		guard let project, project.isTrusted else { return }
		showGitChanges(nil)
		project.git.popUpBranches(from: anchor)
	}

	/// Navigate › Show Problems: the Problems section of the bottom panel.
	@objc func showProblems(_ sender: Any?) {
		shell.show(section: PanelView.problemsSection)
	}

	/// Navigate › Show Outline: the declarations of the open file in the bottom panel.
	@objc func showOutline(_ sender: Any?) {
		shell.show(section: PanelView.outlineSection)
		project?.outline.focus()
	}

	/// Navigate › Type Hierarchy (⌃H): the parents and descendants of the PHP or Go type at the caret.
	@objc func showTypeHierarchy(_ sender: Any?) {
		guard let project = shell.show(section: PanelView.hierarchySection) else { return }
		let pane = focusedPane
		project.hierarchy.show(pane.document, at: pane.editor.caret)
		project.hierarchy.focus()
	}

	/// Navigate › Call Hierarchy (⌃⌥H): the callers and callees of the PHP or Go function at the caret.
	@objc func showCallHierarchy(_ sender: Any?) {
		guard let project = shell.show(section: PanelView.callsSection) else { return }
		let pane = focusedPane
		project.calls.show(pane.document, at: pane.editor.caret)
		project.calls.focus()
	}

	/// Run › Check Xdebug Setup…: the Xdebug section of the bottom panel, which checks PHP.
	@objc func showXdebugCheck(_ sender: Any?) {
		guard let project = shell.show(section: PanelView.xdebugSection) else { return }
		project.xdebug.run(verify: false)
	}

	/// Navigate › Next Bookmark (F3) / Previous Bookmark (⇧F3), on into other files after the last one.
	@objc func nextBookmark(_ sender: Any?) { goToBookmark(forward: true) }
	@objc func previousBookmark(_ sender: Any?) { goToBookmark(forward: false) }

	private func goToBookmark(forward: Bool) {
		guard let bookmarks = project?.bookmarks, let stop = bookmarks.stop(from: focusedPane, forward: forward) else { return NSSound.beep() }
		recordJump()
		bookmarks.go(to: stop)
	}

	/// Navigate › Analyze Project with PHPStan, or stop the running analysis.
	@objc func analyzeProject(_ sender: Any?) {
		if let analysis = project?.phpstan { toggle(analysis, sender) }
	}

	/// The same with golangci-lint.
	@objc func analyzeGoProject(_ sender: Any?) {
		if let analysis = project?.golangci { toggle(analysis, sender) }
	}

	/// The same with oxlint.
	@objc func analyzeScripts(_ sender: Any?) {
		if let analysis = project?.oxlint { toggle(analysis, sender) }
	}

	/// Run › Composer › Check Packages.
	@objc func checkComposerPackages(_ sender: Any?) {
		if let analysis = project?.composerCheck { toggle(analysis, sender) }
	}

	private func toggle(_ analysis: ToolAnalysis, _ sender: Any?) {
		if analysis.isRunning { return analysis.stop() }
		showProblems(sender)
		analysis.analyseProject()
	}

	/// File › Toolchains…: a sheet with the project's PHP and Go.
	@objc func showToolchains(_ sender: Any?) {
		guard let project, project.isTrusted, window.attachedSheet == nil else { return }
		let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
		let view = ToolchainsView(project: project) { [weak self, weak sheet] in
			if let sheet { self?.window.endSheet(sheet) }
		}
		let controller = NSHostingController(rootView: view)
		controller.sizingOptions = .preferredContentSize
		sheet.contentViewController = controller
		window.beginSheet(sheet)
	}

	/// Before a jump away from the focused place (Back returns there).
	func recordJump() { project?.jumps.record(from: self) }

	@objc func navigateBack(_ sender: Any?) { project?.jumps.goBack(in: self) }
	@objc func navigateForward(_ sender: Any?) { project?.jumps.goForward(in: self) }

	/// Navigate › Recent Files… (⌃⌘E): Open Quickly over the files opened lately.
	@objc func showRecentFiles(_ sender: Any?) { showQuickOpen(.recentFiles) }

	/// Navigate › Go to Symbol (⌥⌘O): classes, functions and members by name.
	@objc func goToSymbol(_ sender: Any?) { showQuickOpen(.symbols) }

	/// Navigate › Nette Services: those of the application's container.
	@objc func showNetteServices(_ sender: Any?) { showQuickOpen(.services) }

	/// Navigate › Search Everywhere (Shift twice): files, symbols and actions in one list.
	@objc func searchEverywhere(_ sender: Any?) { showQuickOpen(.everything) }

	/// Help › Find Action (⇧⌘A): any enabled menu command by name.
	@objc func findAction(_ sender: Any?) { showQuickOpen(.actions) }

	private func showQuickOpen(_ mode: QuickOpenPanel.Mode) {
		guard let project else { return }
		if let quickOpen, quickOpen.mode == mode { return quickOpen.makeKeyAndOrderFront(nil) }
		quickOpen?.close()
		let panel = QuickOpenPanel(project: project, owner: self, mode: mode)
		quickOpen = panel
		panel.show(over: window)
	}

	/// The Usages section of the bottom panel with a new search.
	func showUsages(_ name: String, _ search: @escaping @MainActor () async -> [NavigationTarget]?) {
		guard let project = shell.show(section: PanelView.usagesSection) else { return }
		project.usages.show(name, search)
	}

	/// File › Open Quickly… (⇧⌘O): a project file by name.
	@objc func openQuickly(_ sender: Any?) { showQuickOpen(.files) }

	func validateMenuItem(_ item: NSMenuItem) -> Bool {
		switch item.action {
		case #selector(toggleBottomPanel(_:)):
			guard let bottom = shell.panels?.bottom else { return false }
			item.title = bottom.isCollapsed ? Strings.panel.showBottomPanel : Strings.panel.hideBottomPanel
		case #selector(showNextTab(_:)), #selector(showPreviousTab(_:)): return shell.tabs.count > 1
		case #selector(closeEditorSplit(_:)):
			return splitEditor != nil
		case #selector(jumpToDefinition(_:)): return focusedPane.navigation?.supports(.definition) ?? false
		case #selector(jumpToImplementation(_:)): return focusedPane.navigation?.supports(.implementation) ?? false
		case #selector(jumpToTypeDefinition(_:)): return focusedPane.navigation?.supports(.typeDefinition) ?? false
		case #selector(findUsages(_:)): return focusedPane.navigation?.supports(.references) ?? false
		case #selector(jumpToCounterpart(_:)): return focusedPane.navigation?.counterparts?() != nil
		case #selector(jumpToTest(_:)): return focusedPane.navigation?.tests?() != nil
		case #selector(showDocumentation(_:)): return focusedPane.hover?.isAvailable ?? false
		case #selector(showParameterInfo(_:)): return focusedPane.signatureHelp?.isAvailable ?? false
		case #selector(showQuickActions(_:)): return focusedPane.codeActions?.canShowActions ?? false
		case #selector(renameSymbol(_:)): return focusedPane.codeActions?.canRename ?? false
		case #selector(extractMethod(_:)): return focusedPane.codeActions?.canExtractMethod ?? false
		case #selector(moveClass(_:)): return focusedPane.codeActions?.canMoveClass ?? false
		case #selector(changeSignature(_:)): return focusedPane.codeActions?.canChangeSignature ?? false
		case #selector(extractVariable(_:)): return focusedPane.codeActions?.canExtractVariable ?? false
		case #selector(extractConstant(_:)), #selector(extractProperty(_:)), #selector(extractParameter(_:)):
			return focusedPane.codeActions?.canIntroduce ?? false
		case #selector(inlineSymbol(_:)): return focusedPane.codeActions?.canInline ?? false
		case #selector(undoRefactoring(_:)), #selector(redoRefactoring(_:)):
			let isRedo = item.action == #selector(redoRefactoring(_:)), change = WorkspaceEditor.last(in: project, isRedo: isRedo)
			item.title = change.map { WorkspaceEditor.title(of: $0, isRedo: isRedo) } ?? (isRedo ? Strings.menu.redoLastRefactoring : Strings.menu.undoLastRefactoring)
			return change != nil
		case #selector(safeDelete(_:)): return focusedPane.codeActions?.canSafeDelete ?? false
		case #selector(showMarkdownPreview(_:)): return focusedPane.document.text.language?.name == SyntaxLanguage.markdown.name
		case #selector(surroundWith(_:)): return !Surround.choices(for: focusedPane.editor.document.language).isEmpty
		case #selector(formatCode(_:)): return focusedPane.codeActions?.canFormat ?? false
		case #selector(navigateBack(_:)): return project?.jumps.canGoBack ?? false
		case #selector(nextProblem(_:)), #selector(previousProblem(_:)): return focusedPane.editor.document.hasDiagnostics
		case #selector(showTypeHierarchy(_:)), #selector(showCallHierarchy(_:)):
			return project != nil && focusedPane.document.url.map { PHPAutoload.isPHP($0.path) || $0.pathExtension == "go" } == true
		case #selector(showProblems(_:)), #selector(showOutline(_:)), #selector(showTodos(_:)), #selector(showBottomSection(_:)), #selector(showRightSection(_:)),
		     #selector(nextBookmark(_:)), #selector(previousBookmark(_:)): return project != nil
		case #selector(analyzeProject(_:)):
			let running = project?.phpstan.isRunning == true
			item.title = running ? Strings.phpstan.stopAnalysis : Strings.phpstan.analyzeProject
			return running || project?.phpstan.canAnalyse == true
		case #selector(analyzeGoProject(_:)):
			let running = project?.golangci.isRunning == true
			item.title = running ? Strings.golangci.stopAnalysis : Strings.golangci.analyzeProject
			return running || project?.golangci.canAnalyse == true
		case #selector(analyzeScripts(_:)):
			let running = project?.oxlint.isRunning == true
			item.title = running ? Strings.oxlint.stopAnalysis : Strings.oxlint.analyzeProject
			return running || project?.oxlint.canAnalyse == true
		case #selector(checkComposerPackages(_:)):
			let running = project?.composerCheck.isRunning == true
			item.title = running ? Strings.composer.stopCheck : Strings.composer.check
			return running || project?.composerCheck.canAnalyse == true
		case #selector(navigateForward(_:)): return project?.jumps.canGoForward ?? false
		case #selector(showRecentFiles(_:)): return project != nil
		case #selector(showLocalHistory(_:)):
			return document.url != nil && FileDocument.history != nil
		case #selector(showProjectHistory(_:)): return project != nil && FileDocument.history != nil
		case #selector(openQuickly(_:)), #selector(searchEverywhere(_:)), #selector(goToSymbol(_:)), #selector(showNetteServices(_:)), #selector(findAction(_:)), #selector(findInProject(_:)), #selector(newTerminalTab(_:)):
			return project != nil
		case #selector(showToolchains(_:)): return project?.isTrusted == true
		case #selector(newSQLQuery(_:)), #selector(showSQLHistory(_:)): return project != nil
		case #selector(showTableDiagram(_:)): return project.map { $0.hasTableDatabase || $0.migrations.mayExist } ?? false
		case #selector(compareMigrations(_:)): return project.map { $0.migrations.mayExist && $0.databases.targets.contains { $0.connection.kind != .redis } } ?? false
		case #selector(detectMigrations(_:)), #selector(chooseMigrations(_:)), #selector(ignoreMigrations(_:)): return validateMigrations(item)
		case #selector(runSQLStatement(_:)):
			return canRunSQL
		case #selector(explainSQLStatement(_:)):
			return project?.query.chosen?.connection.kind != .redis && canRunSQL
		case #selector(stopSQLQuery(_:)): return project?.madeQuery?.isRunning == true
		case #selector(toggleProjectTrust(_:)):
			guard let project else { return false }
			item.title = project.isTrusted ? Strings.window.restrictProject : Strings.menu.trustProject
		case #selector(toggleRightPanel(_:)):
			guard let right = shell.panels?.inspector else { return false }
			item.title = right.isCollapsed ? Strings.panel.showRightPanel : Strings.panel.hideRightPanel
		case #selector(gitFetch(_:)), #selector(gitPull(_:)), #selector(gitPush(_:)), #selector(gitPushTo(_:)), #selector(gitShowRemotes(_:)), #selector(gitShowPullRequests(_:)), #selector(gitShowActions(_:)), #selector(gitShowWorktrees(_:)), #selector(gitUploadChanges(_:)), #selector(gitNewBranch(_:)), #selector(gitStash(_:)), #selector(gitShowStashes(_:)), #selector(gitCherryPick(_:)), #selector(gitInteractiveRebase(_:)):
			return project?.gitHead != nil // set only in a trusted repository
		case #selector(showDeletedFiles(_:)):
			return project != nil && FileDocument.history != nil
		case #selector(uploadToServer(_:)):
			return project?.isTrusted == true && document.url != nil
		case #selector(compareWithFile(_:)):
			return document.url != nil
		case #selector(compareWithBranch(_:)), #selector(showGitHistory(_:)), #selector(showRepositoryHistory(_:)), #selector(showGitBlame(_:)):
			return gitFileURL != nil
		default: return validateConfigurationItem(item.action) ?? validateRunItem(item.action) ?? validateDebugItem(item.action, item: item) ?? true
		}
		return true
	}
}
