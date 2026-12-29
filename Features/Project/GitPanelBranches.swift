import AppKit

/// The branch menu and the commands for branches, remotes, merges, rebases and stashes.
extension GitPanel {
	/// Runs a menu command once the status is read (the panel may only just have appeared).
	func whenRead(_ command: @escaping () -> Void) {
		pending = command
		if !refreshing { refresh() }
	}

	/// Where a branch without an upstream goes: `origin`, or the only remote.
	var publishRemote: String? {
		if branches.remotes.contains("origin") { return "origin" }
		return branches.remotes.count == 1 ? branches.remotes.first : nil
	}

	@objc func fetch(_ sender: Any?) {
		perform(Strings.git.fetching, reachesRemote: true) { $0.fetch(in: $1, cancel: $2) }
	}

	@objc func pull(_ sender: Any?) {
		guard saveProject() else { return }
		// Git refuses to pull into an unfinished merge, that is no divergence.
		let isOpen = operation != nil || state.changes.contains { $0.kind == .conflicted }
		perform(Strings.git.pulling, reachesRemote: true, { $0.pull(in: $1, cancel: $2) }, success: { [weak self] in
			guard let divergence = $0, let self else { return }
			if isOpen { show(operation?.title ?? Strings.conflict.commitBlocked, detail: "") } else { askToIntegrate(divergence) }
		})
	}

	/// Both sides have new commits: the user chooses how they come together.
	private func askToIntegrate(_ divergence: GitTool.Divergence) {
		guard let window = view.window, let upstream = state.upstream else { return }
		let alert = NSAlert()
		alert.messageText = Strings.conflict.diverged
		alert.setWideText(Strings.conflict.divergedCounts(ahead: divergence.ahead, upstream: upstream, behind: divergence.behind)
			+ "\n\n" + Strings.conflict.divergedDetail)
		alert.addButton(withTitle: Strings.git.merge)
		alert.addButton(withTitle: Strings.rebase.rebase)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { [weak self] response in
			let way: GitTool.Integration
			switch response {
			case .alertFirstButtonReturn: way = .merge
			case .alertSecondButtonReturn: way = .rebase
			default: return
			}
			guard let self, saveProject() else { return }
			perform(title: way == .merge ? Strings.git.merging : Strings.git.rebasing) { $0.integrateUpstream(way, in: $1) }
		}
	}

	@objc func push(_ sender: Any?) {
		var publish: (remote: String, branch: String)?
		// Without a remote or a branch Git says what is missing.
		if state.upstream == nil, let remote = publishRemote, let branch = state.branch { publish = (remote, branch) }
		let target = publish
		perform(Strings.git.pushing, reachesRemote: true) { $0.push(publish: target, in: $1, cancel: $2) } success: { [weak self] _ in self?.watchRuns(of: "HEAD") }
	}

	/// Git › Push To…: the remote and branch are chosen, the upstream changes only when asked.
	@objc func pushTo(_ sender: Any?) {
		guard let window = view.window, project.isTrusted, isRepository, !busy else { return }
		guard let branch = state.branch else { return show(Strings.git.pushNoBranch, detail: "") }
		guard let fallback = publishRemote ?? branches.remotes.first else { return show(Strings.git.noRemote, detail: "") }
		// A remote's name may hold slashes, so the longest one that fits wins.
		let upstreamRemote = state.upstream.flatMap { upstream in
			branches.remotes.filter { upstream.hasPrefix($0 + "/") }.max { $0.count < $1.count }
		}
		let remotes = NSPopUpButton()
		remotes.addItems(withTitles: branches.remotes)
		remotes.selectItem(withTitle: upstreamRemote ?? fallback)
		remotes.setAccessibilityLabel(Strings.git.remote)
		let field = Self.branchNameField(upstreamRemote.flatMap { remote in state.upstream.map { String($0.dropFirst(remote.count + 1)) } } ?? branch)
		let filter = BranchNameFilter()
		field.delegate = filter
		let suggested = field.stringValue
		filter.previous = suggested
		let target = NSStackView(views: [remotes, NSTextField(labelWithString: "/"), field])
		field.widthAnchor.constraint(equalToConstant: 360).isActive = true
		let upstream = NSButton(checkboxWithTitle: Strings.git.setUpstream, target: nil, action: nil)
		// Git's plain push refuses an upstream of another name, so only the same name can become one.
		upstream.toolTip = Strings.git.setUpstreamSameName
		let allowUpstream: () -> Void = { [weak field, weak upstream] in upstream?.isEnabled = field?.stringValue == branch }
		allowUpstream()
		filter.changed = allowUpstream
		upstream.state = state.upstream == nil && upstream.isEnabled ? .on : .off
		let form = NSStackView(views: [target, upstream])
		form.orientation = .vertical
		form.alignment = .leading
		form.frame.size = form.fittingSize
		let alert = NSAlert()
		alert.messageText = Strings.git.pushTo
		alert.informativeText = Strings.git.pushToDetail(name: branch)
		alert.accessoryView = form
		alert.addButton(withTitle: Strings.git.push)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = field
		alert.beginSheetModal(for: window) { [weak self] response in
			// The filter lives as long as the sheet.
			_ = filter
			let name = GitBranchName.chosen(field.stringValue, suggested: suggested)
			guard response == .alertFirstButtonReturn, !name.isEmpty, let remote = remotes.titleOfSelectedItem, let self else { return }
			let setUpstream = upstream.state == .on && name == branch
			perform(Strings.git.pushing, reachesRemote: true) { $0.push(branch, to: remote, branch: name, setUpstream: setUpstream, in: $1, cancel: $2) } success: { [weak self] _ in
				self?.watchRuns(of: "refs/heads/" + branch)
			}
		}
	}

	/// Git changes files on disk: edited ones are saved first, so it sees them and keeps them.
	private func saveProject() -> Bool {
		guard let name = project.saveEditedFiles() else { return true }
		show(Strings.run.saveFirst(name: name), detail: "")
		return false
	}

	/// The branch menu at another place, with the branches read anew. It always opens: when Git does not answer
	/// soon with what is known, and without branches it says why there are none.
	func popUpBranches(from anchor: NSView) {
		// Only the last click opens it, and once.
		branchClicks += 1
		let click = branchClicks
		let open = { [weak self, weak anchor] in
			guard let self, click == branchClicks, let anchor, anchor.window != nil else { return }
			branchClicks += 1
			// Under the button, not over it.
			branchesOrReason().popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.isFlipped ? anchor.bounds.maxY + 4 : -4), in: anchor)
		}
		// From the run loop: the main queue would stand still as long as the menu is open.
		afterRefresh = { RunLoop.main.perform { MainActor.assumeIsolated(open) } }
		RunLoop.main.add(Timer(timeInterval: 0.7, repeats: false) { _ in MainActor.assumeIsolated(open) }, forMode: .default)
		if !refreshing { refresh() } // a panel that has just appeared reads already
	}

	private func branchesOrReason() -> NSMenu {
		if branchButton.isEnabled, let menu = branchButton.menu?.copy() as? NSMenu {
			menu.removeItem(at: 0) // the title of the pull-down
			return menu
		}
		let isFirstRead = refreshing && !isRepository
		let reason = isFirstRead ? Strings.git.reading : statusFailure.map { Strings.git.failed + " " + $0 } ?? running?.title ?? status.stringValue
		let menu = NSMenu()
		menu.autoenablesItems = false
		menu.addItem(withTitle: reason, action: nil, keyEquivalent: "").isEnabled = false
		return menu
	}

	/// The pull-down's first item is its title, then the branches, the current one checked.
	func updateBranchMenu() {
		let menu = NSMenu()
		menu.autoenablesItems = false
		menu.addItem(withTitle: state.branch ?? (isRepository ? Strings.git.detached : Strings.git.branch), action: nil,
		             keyEquivalent: "")
		func add(_ title: String, _ action: Selector, _ value: String? = nil) -> NSMenuItem {
			let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
			item.target = self
			item.representedObject = value
			return item
		}
		_ = add(Strings.git.fetch, #selector(fetch(_:)))
		_ = add(Strings.git.newBranch.withEllipsis, #selector(newBranch(_:)))
		if !branches.local.isEmpty { menu.addItem(.separator()) }
		for name in branches.local {
			let item = menu.addItem(withTitle: name, action: nil, keyEquivalent: "")
			item.state = name == state.branch ? .on : .off
			item.submenu = localBranchMenu(name)
		}
		if !branches.remote.isEmpty { menu.addItem(.separator()) }
		for name in branches.remote {
			menu.addItem(withTitle: name, action: nil, keyEquivalent: "").submenu = commandMenu(name, [
				[(Strings.git.switchTo, #selector(pickRemote(_:)), true)],
				[(Strings.git.copyBranchName, #selector(copyBranchName(_:)), true)],
			])
		}
		if isMerging {
			menu.addItem(.separator())
			_ = add(Strings.git.abortMerge, #selector(abortMerge(_:)))
		}
		if isRebasing {
			menu.addItem(.separator())
			let noConflicts = !state.changes.contains { $0.kind == .conflicted }
			_ = add(Strings.rebase.continueRebase, #selector(continueRebase(_:))).isEnabled = noConflicts
			_ = add(Strings.rebase.skip, #selector(skipRebase(_:)))
			_ = add(Strings.rebase.abort, #selector(abortRebase(_:)))
		}
		if isCherryPicking {
			menu.addItem(.separator())
			_ = add(Strings.cherryPick.abort, #selector(abortCherryPick(_:)))
		}
		MenuIcons.apply(to: menu)
		branchButton.menu = menu
	}

	/// What can be done with one local branch. Nothing happens to it before a command is chosen.
	private func localBranchMenu(_ name: String) -> NSMenu {
		let tracked = branches.tracking.contains(name)
		let copy = (Strings.git.copyBranchName, #selector(copyBranchName(_:)), true)
		let rename = (Strings.git.renameBranch.withEllipsis, #selector(renameBranch(_:)), !isRebasing)
		if name == state.branch {
			return commandMenu(name, [[(Strings.git.pull, #selector(pull(_:)), tracked), (Strings.git.push, #selector(push(_:)), true)],
			                          [rename, copy]])
		}
		let combines = state.branch != nil && !isRebasing
		return commandMenu(name, [
			[(Strings.git.switchTo, #selector(pickLocal(_:)), true), (Strings.git.pull, #selector(pullBranch(_:)), tracked)],
			[(Strings.git.mergeInto(current: state.branch ?? ""), #selector(mergeBranch(_:)), combines),
			 (Strings.git.rebaseCurrentOnto(name: name), #selector(rebaseBranch(_:)), combines)].filter { _ in state.branch != nil },
			[rename, copy],
			[(Strings.git.deleteBranch.withEllipsis, #selector(deleteBranch(_:)), !isRebasing)],
		])
	}

	private func commandMenu(_ branch: String, _ groups: [[(title: String, action: Selector, enabled: Bool)]]) -> NSMenu {
		let menu = NSMenu()
		menu.autoenablesItems = false
		for group in groups where !group.isEmpty {
			if menu.numberOfItems > 0 { menu.addItem(.separator()) }
			for (title, action, enabled) in group {
				let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
				item.target = self
				item.representedObject = branch
				item.isEnabled = enabled
			}
		}
		return menu
	}

	@objc private func pullBranch(_ sender: NSMenuItem) {
		guard let name = sender.representedObject as? String else { return }
		perform(Strings.git.pulling, reachesRemote: true) { $0.pullBranch(name, in: $1, cancel: $2) }
	}

	@objc private func copyBranchName(_ sender: NSMenuItem) {
		guard let name = sender.representedObject as? String else { return }
		NSPasteboard.general.clearContents()
		NSPasteboard.general.setString(name, forType: .string)
	}

	@objc private func renameBranch(_ sender: NSMenuItem) {
		guard let old = sender.representedObject as? String else { return }
		askBranchName(Strings.git.renameBranch, detail: Strings.git.renameBranchDetail, initial: old, button: Strings.codeActions.rename) { [weak self] name in
			guard name != old else { return }
			self?.perform { $0.renameBranch(old, to: name, in: $1) }
		}
	}

	static func branchNameField(_ name: String) -> NSTextField {
		let field = NSTextField(string: name)
		field.keepOnOneLine()
		field.placeholderString = Strings.git.branchName
		field.setAccessibilityLabel(Strings.git.branchName)
		return field
	}

	/// Asks for the name of a branch in a sheet, cleaned as it is typed.
	private func askBranchName(_ title: String, detail: String, initial: String = "", button: String, then command: @escaping (String) -> Void) {
		guard let window = view.window, project.isTrusted, isRepository, !busy else { return }
		let alert = NSAlert()
		alert.messageText = title
		alert.informativeText = detail
		let field = Self.branchNameField(initial)
		field.frame = NSRect(x: 0, y: 0, width: 520, height: 24)
		let filter = BranchNameFilter()
		filter.previous = initial
		field.delegate = filter
		alert.accessoryView = field
		alert.addButton(withTitle: button)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = field
		alert.beginSheetModal(for: window) { response in
			// The filter lives as long as the sheet.
			_ = filter
			let name = GitBranchName.chosen(field.stringValue, suggested: initial)
			if response == .alertFirstButtonReturn, !name.isEmpty { command(name) }
		}
	}

	/// Asks first, then runs the command.
	private func confirm(_ question: String, detail: String, button: String, destructive: Bool = false,
	                     then command: @escaping () -> Void) {
		guard let window = view.window, project.isTrusted, !busy else { return }
		let alert = NSAlert()
		alert.messageText = question
		alert.informativeText = detail
		alert.addButton(withTitle: button).hasDestructiveAction = destructive
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { response in
			if response == .alertFirstButtonReturn { command() }
		}
	}

	@objc private func mergeBranch(_ sender: NSMenuItem) {
		guard let name = sender.representedObject as? String, let current = state.branch else { return }
		confirm(Strings.git.mergeQuestion(name: name, current: current), detail: Strings.git.mergeDetail,
		        button: Strings.git.merge) { [weak self] in
			guard let self, saveProject() else { return }
			perform(title: Strings.git.merging) { $0.merge(name, in: $1) }
		}
	}

	@objc private func deleteBranch(_ sender: NSMenuItem) {
		guard let name = sender.representedObject as? String else { return }
		confirm(Strings.git.deleteBranchQuestion(name: name), detail: Strings.git.deleteBranchDetail,
		        button: Strings.git.deleteBranch, destructive: true) { [weak self] in
			self?.perform({ $0.deleteBranch(name, in: $1) }, success: { unmerged in
				if let unmerged { self?.confirmForcedDelete(name, unmerged) }
			})
		}
	}

	/// Git refused the branch. After a squash merge that is usual, so it can still go.
	private func confirmForcedDelete(_ name: String, _ unmerged: GitUnmergedBranch) {
		let detail = unmerged.onlyHere > 0 ? Strings.git.unmergedDetail(count: unmerged.onlyHere) : Strings.git.unmergedElsewhere
		confirm(Strings.git.unmergedQuestion(name: name),
		        detail: detail + "\n\n" + Strings.git.unmergedRestore(command: "git branch \(name) \(unmerged.commit.prefix(10))"),
		        button: Strings.git.deleteAnyway, destructive: true) { [weak self] in
			self?.perform { $0.deleteUnmergedBranch(name, at: unmerged.commit, in: $1) }
		}
	}

	@objc private func abortMerge(_ sender: Any?) {
		confirm(Strings.git.abortMergeQuestion, detail: Strings.git.abortMergeDetail, button: Strings.git.abortMerge,
		        destructive: true) { [weak self] in
			guard let self, saveProject() else { return }
			perform { $0.abortMerge(in: $1) }
		}
	}

	@objc private func rebaseBranch(_ sender: NSMenuItem) {
		guard let name = sender.representedObject as? String, let current = state.branch, let window = view.window,
		      project.isTrusted, !busy, !isMerging, !isCherryPicking, let root else { return }
		let upstream = state.upstream
		Task { [self] in
			var pushed = 0
			if let upstream, let git = await ToolsModel.shared.gitTool() {
				pushed = await Task.detached(priority: .userInitiated) { git.pushedCommitsRewritten(onto: name, upstream: upstream, in: root) }.value
			}
			let alert = NSAlert()
			alert.messageText = Strings.rebase.question(current: current, name: name)
			alert.informativeText = Strings.rebase.detail + (pushed > 0 ? "\n\n" + Strings.rebase.pushedDetail(count: pushed) : "")
			alert.addButton(withTitle: Strings.rebase.rebase).hasDestructiveAction = pushed > 0
			alert.addButton(withTitle: Strings.common.cancel)
			alert.beginSheetModal(for: window) { [weak self] response in
				guard response == .alertFirstButtonReturn, let self, saveProject() else { return }
				perform(title: Strings.git.rebasing) { $0.rebase(onto: name, in: $1) }
			}
		}
	}

	@objc func continueRebase(_ sender: Any?) {
		guard saveProject() else { return }
		perform(title: Strings.git.rebasing, { git, root in git.withoutConflicts(in: root) { git.rebase(.continue, in: root) } },
		        success: { [weak self] in self?.refuseMarkers(in: $0) })
	}

	/// Gives up the merge, rebase or cherry-pick that is not finished, once confirmed.
	@objc func abortOperation(_ sender: Any?) {
		switch operation {
		case .merge: abortMerge(sender)
		case .rebase: abortRebase(sender)
		case .cherryPick: abortCherryPick(sender)
		case nil: break
		}
	}

	@objc private func skipRebase(_ sender: Any?) {
		confirm(Strings.rebase.skipQuestion, detail: Strings.rebase.skipDetail, button: Strings.rebase.skip, destructive: true) { [weak self] in
			guard let self, saveProject() else { return }
			perform(title: Strings.git.rebasing) { $0.rebase(.skip, in: $1) }
		}
	}

	@objc private func abortRebase(_ sender: Any?) {
		confirm(Strings.rebase.abortQuestion, detail: Strings.rebase.abortDetail, button: Strings.rebase.abort, destructive: true) { [weak self] in
			guard let self, saveProject() else { return }
			perform { $0.rebase(.abort, in: $1) }
		}
	}

	@objc private func abortCherryPick(_ sender: Any?) {
		confirm(Strings.cherryPick.abortQuestion, detail: Strings.cherryPick.abortDetail, button: Strings.cherryPick.abort,
		        destructive: true) { [weak self] in
			guard let self, saveProject() else { return }
			perform { $0.abortCherryPick(in: $1) }
		}
	}

	/// Windows that run Git close when the project goes back to Restricted Mode.
	func closeCommandWindows() {
		let windows = [stashWindow?.window, remotesWindow?.window, pullRequestsWindow?.window, actionsWindow?.window, worktreesWindow?.window, cherryPickWindow?.window, rebaseWindow?.window, previewWindow]
		for window in windows { window?.close() }
	}

	/// Git › Cherry-Pick…
	@objc func showCherryPick(_ sender: Any?) {
		guard project.isTrusted, isRepository, !busy, let root, let current = state.branch,
		      !isMerging, !isCherryPicking, !isRebasing else { return }
		let others = branches.local.filter { $0 != current }
		guard !others.isEmpty else { return show(Strings.cherryPick.noBranches, detail: "") }
		if let cherryPickWindow { return cherryPickWindow.window.makeKeyAndOrderFront(nil) }
		let picker = CherryPickWindow(root: root, current: current, branches: others)
		picker.onPick = { [weak self] hashes in
			guard let self, saveProject() else { return }
			perform(title: Strings.git.cherryPicking) { $0.cherryPick(hashes, in: $1) }
		}
		picker.onClose = { [weak self] in self?.cherryPickWindow = nil }
		cherryPickWindow = picker
	}

	/// Git › Interactive Rebase…
	@objc func showInteractiveRebase(_ sender: Any?) {
		guard project.isTrusted, isRepository, !busy, let root, let current = state.branch,
		      !isMerging, !isCherryPicking, !isRebasing else { return }
		if let rebaseWindow { return rebaseWindow.window.makeKeyAndOrderFront(nil) }
		let editor = RebaseWindow(root: root, branch: current, upstream: state.upstream, count: state.ahead > 0 ? state.ahead : 5)
		editor.onStart = { [weak self] base, plan in
			guard let self, saveProject() else { return }
			perform(title: Strings.git.rebasing) { $0.rebase(since: base, plan: plan, in: $1) }
		}
		editor.onClose = { [weak self] in self?.rebaseWindow = nil }
		rebaseWindow = editor
	}

	@objc private func pickLocal(_ sender: NSMenuItem) {
		guard let name = sender.representedObject as? String, name != state.branch, saveProject() else { return }
		perform(title: Strings.git.switching) { $0.switchBranch(name, in: $1) }
	}

	@objc private func pickRemote(_ sender: NSMenuItem) {
		guard let name = sender.representedObject as? String, saveProject() else { return }
		perform(title: Strings.git.switching) { $0.trackBranch(name, in: $1) }
	}

	@objc func newBranch(_ sender: Any?) {
		askBranchName(Strings.git.newBranch, detail: Strings.git.newBranchDetail, button: Strings.git.createBranch) { [weak self] name in
			guard let self, saveProject() else { return }
			perform { $0.createBranch(name, in: $1) }
		}
	}

	/// Git › Stash Changes…: puts the local changes aside, with a message.
	@objc func stashChanges(_ sender: Any?) {
		guard let window = view.window, project.isTrusted, isRepository, !busy else { return }
		let alert = NSAlert()
		alert.messageText = Strings.stash.stashChanges
		alert.informativeText = Strings.stash.detail
		let field = NSTextField(frame: .zero)
		field.keepOnOneLine()
		field.widthAnchor.constraint(equalToConstant: 420).isActive = true
		field.placeholderString = Strings.stash.message
		field.setAccessibilityLabel(Strings.stash.message)
		let untracked = NSButton(checkboxWithTitle: Strings.stash.includeUntracked, target: nil, action: nil)
		let stack = NSStackView(views: [field, untracked])
		stack.orientation = .vertical
		stack.alignment = .leading
		stack.frame.size = NSSize(width: 420, height: 56)
		alert.accessoryView = stack
		alert.addButton(withTitle: Strings.stash.stash)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = field
		alert.beginSheetModal(for: window) { [weak self] response in
			guard response == .alertFirstButtonReturn, let self, saveProject() else { return }
			let message = field.stringValue.trimmingCharacters(in: .whitespaces), all = untracked.state == .on
			perform(title: Strings.git.stashing) { $0.stashPush(message: message, includeUntracked: all, in: $1) }
		}
	}

	/// Git › Stashes…
	@objc func showStashes(_ sender: Any?) {
		guard project.isTrusted, isRepository, let root else { return }
		if let stashWindow { return stashWindow.window.makeKeyAndOrderFront(nil) }
		let stashes = StashWindow(root: root)
		stashes.prepare = { [weak self] in self?.saveProject() ?? false }
		stashes.onChange = { [weak self] in self?.refresh() }
		stashes.onClose = { [weak self] in self?.stashWindow = nil }
		stashWindow = stashes
	}

	/// Git › Pull Requests…
	func showPullRequests() {
		guard project.isTrusted, isRepository, let root else { return }
		if let pullRequestsWindow { return pullRequestsWindow.window.makeKeyAndOrderFront(nil) }
		let requests = PullRequestsWindow(root: root)
		requests.prepare = { [weak self] in self?.saveProject() ?? false }
		requests.onChange = { [weak self] in self?.refresh() }
		requests.onClose = { [weak self] in self?.pullRequestsWindow = nil }
		pullRequestsWindow = requests
	}

	/// Git › GitHub Actions…, with a run of `commit` selected when given.
	func showActions(commit: String? = nil) {
		guard project.isTrusted, isRepository, let root else { return }
		if let actionsWindow {
			actionsWindow.select(commit: commit)
			return actionsWindow.window.makeKeyAndOrderFront(nil)
		}
		let actions = ActionsWindow(root: root, project: project)
		actions.select(commit: commit)
		actions.onClose = { [weak self] in self?.actionsWindow = nil }
		actionsWindow = actions
	}

	/// The status bar follows the runs that a push started.
	private func watchRuns(of revision: String) {
		root.map { project.runWatch.follow(revision, in: $0) }
	}

	/// Git › Worktrees…
	func showWorktrees() {
		guard project.isTrusted, isRepository, let root else { return }
		if let worktreesWindow { return worktreesWindow.window.makeKeyAndOrderFront(nil) }
		let worktrees = WorktreesWindow(root: root)
		worktrees.onOpen = { (NSApp.delegate as? AppDelegate)?.openProject($0) }
		worktrees.onClose = { [weak self] in self?.worktreesWindow = nil }
		worktreesWindow = worktrees
	}

	/// Git › Remotes…
	@objc func showRemotes(_ sender: Any?) {
		guard project.isTrusted, isRepository, let root else { return }
		if let remotesWindow { return remotesWindow.window.makeKeyAndOrderFront(nil) }
		let remotes = RemotesWindow(root: root)
		remotes.isAllowed = { [weak self] in self?.project.isTrusted == true }
		remotes.onChange = { [weak self] in self?.refresh() }
		remotes.onClose = { [weak self] in self?.remotesWindow = nil }
		remotesWindow = remotes
	}
}

/// Keeps the field of a new branch to a name Git accepts, typed or pasted.
private final class BranchNameFilter: NSObject, NSTextFieldDelegate {
	/// Runs after each edit, with the name already cleaned.
	var changed: (() -> Void)?
	/// The text before the last edit, to tell a paste from typing.
	var previous = ""

	func controlTextDidChange(_ note: Notification) {
		defer {
			previous = (note.object as? NSTextField)?.stringValue ?? ""
			changed?()
		}
		guard let field = note.object as? NSTextField, let editor = field.currentEditor() as? NSTextView,
		      !editor.hasMarkedText() else { return }
		let text = field.stringValue
		var name = GitBranchName.sanitized(text, final: false)
		// A pasted name loses its trailing hyphens at once, a typed one may still go on.
		if GitBranchName.isPaste(from: previous, to: text) {
			while name.hasSuffix("-") { name.removeLast() }
		}
		guard name != text else { return }
		let before = (text as NSString).substring(to: min(editor.selectedRange().location, (text as NSString).length))
		field.stringValue = name
		let caret = min(GitBranchName.sanitized(before, final: false).utf16.count, name.utf16.count)
		editor.setSelectedRange(NSRange(location: caret, length: 0))
	}
}
