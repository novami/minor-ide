import AppKit
import MinorUI

/// Git: a section of the bottom panel with the changed files, each checked when it is in the
/// next commit, the commit message, the branches, and fetch, pull and push. Nothing runs in
/// Restricted Mode.
@MainActor
final class GitPanel: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTextViewDelegate, NSMenuDelegate {
	let view = PanelContentView()
	private let project: Project
	private let status = NSTextField(labelWithString: "")
	private let table = ActionOutline()
	/// The changes as folders and files, and the folders the user closed.
	private var tree: [GitNode] = []
	private var collapsed = Set<String>()
	private var rebuilding = false
	private let listScroll = NSScrollView()
	private let messageScroll = NSTextView.scrollableTextView()
	private let diffScroll = DiffTextView.scrollableTextView()
	private lazy var diffView = diffScroll.documentView as? NSTextView ?? NSTextView()
	/// Made with the first diff, creating it earlier costs megabytes of memory.
	private var diffMode: NSButton?
	private static let sideBySideKey = "gitDiffSideBySide"
	/// Made the first time the changes are shown side by side.
	private var sideBySide: SideBySideView?
	/// Runs once the next refresh has finished.
	private var afterRefresh: (() -> Void)?
	private var diffToken = 0
	private lazy var message = messageScroll.documentView as? NSTextView ?? NSTextView()
	private let amend = NSButton(checkboxWithTitle: Strings.git.amend, target: nil, action: nil)
	private let commitButton = NSButton(title: Strings.git.commit, target: nil, action: nil)
	private let stageAllButton = NSButton(title: Strings.git.stageAll, target: nil, action: nil)
	private let branchButton = NSPopUpButton(frame: .zero, pullsDown: true)
	private let fetchButton = NSButton(title: Strings.git.fetch, target: nil, action: nil)
	private let pullButton = NSButton(title: Strings.git.pull, target: nil, action: nil)
	private let pushButton = NSButton(title: Strings.git.push, target: nil, action: nil)
	private let cancelButton = NSButton(title: Strings.common.cancel, target: nil, action: nil)
	private var branches = GitBranches()

	private var root: URL?
	private var state = GitStatus()
	private var isRepository = false
	/// What Git said when the status could not be read.
	private var statusFailure: String?
	/// A command that changes the repository is running.
	private var busy = false
	/// The command that can be cancelled and what the status says meanwhile.
	private var running: (title: String, token: CancelToken)?
	private var refreshing = false
	private var refreshAgain = false
	private var refreshPending = false
	private var pending: (() -> Void)?
	/// The message written before Amend replaced it.
	private var ownMessage = ""
	private var compareWindows: [CompareWindow] = []
	private var conflictWindows: [ConflictWindow] = []
	private var stashWindow: StashWindow?
	private var hunkWindows: [String: StageHunksWindow] = [:]
	private var cherryPickWindow: CherryPickWindow?
	private var rebaseWindow: RebaseWindow?

	init(project: Project) {
		self.project = project
		super.init()
		build()
		view.onShow = { [weak self] in self?.refresh() }
		project.onTrustChange.append { [weak self] in
			guard let self else { return }
			if !project.isTrusted { closeCommandWindows() }
			refresh()
		}
		update()
	}

	private func build() {
		status.textColor = .secondaryLabelColor
		status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		status.lineBreakMode = .byTruncatingTail
		status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		let column = NSTableColumn(identifier: .init("change"))
		table.addTableColumn(column)
		table.outlineTableColumn = column
		table.headerView = nil
		table.style = .plain
		MinorMetrics.list.apply(to: table)
		table.allowsMultipleSelection = true
		table.dataSource = self
		table.delegate = self
		table.target = self
		table.doubleAction = #selector(rowOpened(_:))
		table.onReturn = { [weak self] in self?.showDiff() }
		table.onSpace = { [weak self] in self?.toggleSelected() }
		table.setAccessibilityLabel(Strings.common.changes)
		let menu = NSMenu()
		menu.delegate = self
		table.menu = menu
		let list = listScroll
		list.documentView = table
		list.hasVerticalScroller = true
		list.hasHorizontalScroller = true // long names scroll instead of wrapping
		table.columnAutoresizingStyle = .noColumnAutoresizing
		list.contentView.postsFrameChangedNotifications = true
		NotificationCenter.default.addObserver(self, selector: #selector(listResized), name: NSView.frameDidChangeNotification,
		                                       object: list.contentView)
		list.autohidesScrollers = true
		list.drawsBackground = false

		let diff = diffScroll
		diff.borderType = .bezelBorder
		diff.hasHorizontalScroller = true
		diffView.isEditable = false
		diffView.isHorizontallyResizable = true
		diffView.textContainer?.widthTracksTextView = false
		diffView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
		diffView.setAccessibilityLabel(Strings.compare.comparison)

		let text = messageScroll
		text.borderType = .bezelBorder
		message.isRichText = false
		message.allowsUndo = true
		message.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
		message.isAutomaticQuoteSubstitutionEnabled = false
		message.isAutomaticDashSubstitutionEnabled = false
		message.isAutomaticTextReplacementEnabled = false
		message.delegate = self
		message.setAccessibilityLabel(Strings.git.message)

		for (button, action) in [(amend, #selector(toggleAmend(_:))), (commitButton, #selector(commit(_:))),
		                         (stageAllButton, #selector(stageAll(_:))), (fetchButton, #selector(fetch(_:))),
		                         (pullButton, #selector(pull(_:))), (pushButton, #selector(push(_:))),
		                         (cancelButton, #selector(cancelCommand(_:)))] {
			button.target = self
			button.action = action
			button.controlSize = .small
		}
		commitButton.keyEquivalent = "\r"
		commitButton.keyEquivalentModifierMask = .command
		branchButton.controlSize = .small
		branchButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		branchButton.setAccessibilityLabel(Strings.git.branch)
		branchButton.setContentCompressionResistancePriority(.defaultLow + 1, for: .horizontal)
		let header = NSStackView(views: [branchButton, fetchButton, pullButton, pushButton, cancelButton])
		header.spacing = 6

		for v in [header, status, stageAllButton, list, text, amend, commitButton, diff] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			view.addSubview(v)
		}
		NSLayoutConstraint.activate([
			header.topAnchor.constraint(equalTo: view.topAnchor, constant: 6),
			header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
			header.trailingAnchor.constraint(lessThanOrEqualTo: list.trailingAnchor, constant: -8),
			branchButton.widthAnchor.constraint(lessThanOrEqualToConstant: 240),
			status.centerYAnchor.constraint(equalTo: stageAllButton.centerYAnchor),
			status.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
			status.trailingAnchor.constraint(lessThanOrEqualTo: stageAllButton.leadingAnchor, constant: -8),
			stageAllButton.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 6),
			stageAllButton.trailingAnchor.constraint(equalTo: list.trailingAnchor, constant: -8),
			list.topAnchor.constraint(equalTo: stageAllButton.bottomAnchor, constant: 6),
			list.leadingAnchor.constraint(equalTo: view.leadingAnchor),
			list.widthAnchor.constraint(equalTo: view.widthAnchor, multiplier: 0.42),
			list.bottomAnchor.constraint(equalTo: text.topAnchor, constant: -6),
			text.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
			text.trailingAnchor.constraint(equalTo: list.trailingAnchor, constant: -8),
			text.heightAnchor.constraint(equalToConstant: 40), // two lines
			text.bottomAnchor.constraint(equalTo: commitButton.topAnchor, constant: -6),
			diff.topAnchor.constraint(equalTo: view.topAnchor, constant: 28), // below the side by side check box
			diff.leadingAnchor.constraint(equalTo: list.trailingAnchor, constant: 8),
			diff.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
			diff.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -6),
			amend.leadingAnchor.constraint(equalTo: text.leadingAnchor),
			amend.centerYAnchor.constraint(equalTo: commitButton.centerYAnchor),
			amend.trailingAnchor.constraint(lessThanOrEqualTo: commitButton.leadingAnchor, constant: -8),
			commitButton.trailingAnchor.constraint(equalTo: text.trailingAnchor),
			commitButton.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -6),
		])
	}

	/// The check box above the diff.
	private func addDiffMode() {
		guard diffMode == nil else { return }
		let button = NSButton(checkboxWithTitle: Strings.compare.sideBySide, target: self, action: #selector(diffModeChanged(_:)))
		button.controlSize = .small
		button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		button.state = UserDefaults.standard.bool(forKey: Self.sideBySideKey) ? .on : .off
		button.translatesAutoresizingMaskIntoConstraints = false
		view.addSubview(button)
		NSLayoutConstraint.activate([
			button.topAnchor.constraint(equalTo: view.topAnchor, constant: 7),
			button.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
		])
		diffMode = button
	}

	/// Puts the keyboard focus on the commit message.
	func focus() { view.window?.makeFirstResponder(message) }

	/// Stops a running command when the project closes.
	func stop() { running?.token.cancel() }

	// MARK: Status

	/// Reads the status once per burst of file events, and only while the panel is on screen
	/// (it reads again when shown).
	func filesChanged() {
		guard view.window != nil, !refreshPending else { return }
		refreshPending = true
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
			self?.refreshPending = false
			self?.refresh()
		}
	}

	/// True when the repository `root` is the project folder or lies inside it (links followed).
	nonisolated static func isInside(_ root: URL, _ folder: URL) -> Bool {
		let path = root.resolvingSymlinksInPath().standardizedFileURL.path
		let base = folder.resolvingSymlinksInPath().standardizedFileURL.path
		return path == base || path.hasPrefix(base + "/")
	}

	func refresh() {
		guard project.isTrusted else {
			root = nil
			state = GitStatus()
			branches = GitBranches()
			isRepository = false
			updateBranchMenu()
			return update()
		}
		guard !refreshing else { return refreshAgain = true }
		refreshing = true
		let folder = project.url
		Task {
			let git = await ToolsModel.shared.gitTool()
			let result = await Task.detached(priority: .userInitiated) { () -> (URL, Result<GitStatus, GitFailure>, GitBranches)? in
				// A repository around the project was never trusted (its config could name programs).
				guard let git, let root = git.repositoryRoot(of: folder), Self.isInside(root, folder) else { return nil }
				return (root, git.status(in: root), git.branches(in: root))
			}.value
			refreshing = false
			if project.isTrusted {
				root = result?.0
				isRepository = result != nil
				let selected = Set(selectedChanges.map(\.path))
				state = GitStatus()
				branches = result?.2 ?? GitBranches()
				statusFailure = nil
				switch result?.1 {
				case .success(let status): state = status
				case .failure(let failure): statusFailure = failure.message
				case nil: break
				}
				reloadTree(selecting: selected)
				updateBranchMenu()
				update()
			}
			if !refreshAgain, let after = afterRefresh {
				afterRefresh = nil
				DispatchQueue.main.async(execute: after)
			}
			if refreshAgain {
				refreshAgain = false
				refresh()
			} else if let command = pending {
				pending = nil
				command()
			}
		}
	}

	private func update() {
		if !project.isTrusted || !isRepository { reloadTree(selecting: []) }
		let old = status.stringValue
		let staged = state.changes.count { $0.staging != .none }
		if let running {
			status.stringValue = running.title
		} else if !project.isTrusted {
			status.stringValue = Strings.git.restricted
		} else if !isRepository {
			status.stringValue = Strings.git.noRepository
		} else if statusFailure != nil {
			status.stringValue = Strings.git.failed
		} else {
			status.stringValue = state.changes.isEmpty ? Strings.git.clean
				: Strings.git.stagedCount(staged: staged, count: state.changes.count)
		}
		status.toolTip = statusFailure
		if status.stringValue != old { NSAccessibility.post(element: status, notification: .valueChanged) }
		let ready = isRepository && statusFailure == nil && !busy
		message.isEditable = isRepository && running == nil
		amend.isEnabled = ready
		stageAllButton.isEnabled = ready && state.changes.contains { $0.kind != .conflicted && $0.staging != .full }
		cancelButton.isHidden = running == nil
		branchButton.isEnabled = ready
		fetchButton.isEnabled = ready && !branches.remotes.isEmpty
		pullButton.isEnabled = ready && state.upstream != nil
		pushButton.isEnabled = ready && state.branch != nil && (state.upstream != nil || publishRemote != nil)
		pullButton.title = state.behind > 0 ? Strings.git.pull + " ↓" + String(state.behind) : Strings.git.pull
		pushButton.title = state.ahead > 0 ? Strings.git.push + " ↑" + String(state.ahead) : Strings.git.push
		pushButton.toolTip = state.upstream ?? publishRemote.map { Strings.git.publishTo(remote: $0) }
		pullButton.toolTip = state.upstream
		let hasMessage = !message.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
		let hasConflict = state.changes.contains { $0.kind == .conflicted }
		// Amend may change only the message, a finished merge may have nothing staged.
		let hasContent = staged > 0 || amend.state == .on || isMerging || isCherryPicking
		commitButton.isEnabled = ready && hasMessage && hasContent && !hasConflict && !isRebasing
	}

	private var isMerging: Bool { isOpen("MERGE_HEAD") }
	private var isCherryPicking: Bool { isOpen("CHERRY_PICK_HEAD") }
	private var isRebasing: Bool { isOpen("rebase-merge") || isOpen("rebase-apply") }

	private func isOpen(_ marker: String) -> Bool {
		guard let root, let git = GitHead.gitDirectory(for: root) else { return false }
		return FileManager.default.fileExists(atPath: git.appendingPathComponent(marker).path)
	}

	func textDidChange(_ notification: Notification) { update() }

	// MARK: Commands

	/// Runs a command that changes the repository, shows its failure and reads the status again.
	private func perform<T: Sendable>(_ command: @escaping @Sendable (GitTool, URL) -> Result<T, GitFailure>,
	                                  success: (() -> Void)? = nil) {
		guard project.isTrusted, !busy, let root else { return }
		busy = true
		update()
		Task {
			let git = await ToolsModel.shared.gitTool()
			var result: Result<T, GitFailure>?
			if let git, project.isTrusted {
				result = await Task.detached(priority: .userInitiated) { command(git, root) }.value
			}
			let cancelled = running?.token.isCancelled == true
			busy = false
			running = nil
			switch result {
			case .success: success?()
			case .failure(let failure): if !cancelled { report(failure) }
			case nil: break
			}
			update()
			project.refreshGitHead()
			refresh()
		}
	}

	/// A command that may take long, with Cancel and `title` as the status.
	private func perform<T: Sendable>(_ title: String,
	                                  _ command: @escaping @Sendable (GitTool, URL, CancelToken) -> Result<T, GitFailure>,
	                                  success: (() -> Void)? = nil) {
		guard project.isTrusted, !busy, root != nil else { return }
		let token = CancelToken()
		running = (title, token)
		perform({ command($0, $1, token) }, success: success)
	}

	@objc private func cancelCommand(_ sender: Any?) { running?.token.cancel() }

	/// Git reads the files from disk. False (with a message) when one cannot be saved
	/// without asking.
	private func save(_ changes: [GitChange]) -> Bool {
		guard let root else { return false }
		for change in changes {
			guard let doc = FileDocument.document(for: root.appendingPathComponent(change.path)),
			      doc.isEdited, !doc.autoSave() else { continue }
			show(Strings.run.saveFirst(name: (change.path as NSString).lastPathComponent), detail: "")
			return false
		}
		return true
	}

	private func stage(_ changes: [GitChange]) {
		guard !changes.isEmpty, save(changes) else { return }
		let paths = changes.map(\.path)
		perform { $0.stage(paths, in: $1) }
	}

	private func unstage(_ changes: [GitChange]) {
		guard !changes.isEmpty else { return }
		perform { $0.unstage(changes, in: $1) }
	}

	/// A conflicted file is only added one at a time, so it is never marked resolved by accident.
	@objc private func stageAll(_ sender: Any?) {
		stage(state.changes.filter { $0.kind != .conflicted && $0.staging != .full })
	}

	@objc private func toggle(_ sender: NSButton) {
		guard let node = table.item(atRow: table.row(for: sender)) as? GitNode else { return }
		if let change = node.change {
			if change.staging == .full { unstage([change]) } else { stage([change]) }
		} else if node.staging == .full {
			unstage(node.changes)
		} else {
			stage(node.changes.filter { $0.kind != .conflicted && $0.staging != .full })
		}
	}

	private func toggleSelected() {
		let changes = selectedChanges
		if changes.allSatisfy({ $0.staging == .full }) {
			unstage(changes)
		} else {
			stage(changes.filter { $0.staging != .full })
		}
	}

	@objc private func toggleAmend(_ sender: Any?) {
		guard amend.state == .on else {
			message.string = ownMessage
			return update()
		}
		ownMessage = message.string
		update()
		guard ownMessage.isEmpty, let root else { return }
		Task {
			guard let git = await ToolsModel.shared.gitTool(), project.isTrusted else { return }
			let last = await Task.detached { git.lastMessage(in: root) }.value
			guard amend.state == .on, message.string.isEmpty, let last else { return }
			message.string = last
			update()
		}
	}

	@objc private func commit(_ sender: Any?) {
		let text = message.string.trimmingCharacters(in: .whitespacesAndNewlines)
		let isAmend = amend.state == .on
		guard !text.isEmpty else { return }
		perform(Strings.git.committing, { $0.commit(message: text, amend: isAmend, in: $1, cancel: $2) },
		        success: { [weak self] in
		        	self?.message.string = ""
		        	self?.ownMessage = ""
		        	self?.amend.state = .off
		        })
	}

	// MARK: Branches and remotes

	/// Runs a menu command once the status is read (the panel may only just have appeared).
	func whenRead(_ command: @escaping () -> Void) {
		pending = command
		if !refreshing { refresh() }
	}

	/// Where a branch without an upstream goes: `origin`, or the only remote.
	private var publishRemote: String? {
		if branches.remotes.contains("origin") { return "origin" }
		return branches.remotes.count == 1 ? branches.remotes.first : nil
	}

	@objc func fetch(_ sender: Any?) {
		perform(Strings.git.fetching) { $0.fetch(in: $1, cancel: $2) }
	}

	@objc func pull(_ sender: Any?) {
		guard saveProject() else { return }
		perform(Strings.git.pulling) { $0.pull(in: $1, cancel: $2) }
	}

	@objc func push(_ sender: Any?) {
		var publish: (remote: String, branch: String)?
		// Without a remote or a branch Git says what is missing.
		if state.upstream == nil, let remote = publishRemote, let branch = state.branch { publish = (remote, branch) }
		let target = publish
		perform(Strings.git.pushing) { $0.push(publish: target, in: $1, cancel: $2) }
	}

	/// Git changes files on disk: edited ones are saved first, so it sees them and keeps them.
	private func saveProject() -> Bool {
		guard let name = project.saveEditedFiles() else { return true }
		show(Strings.run.saveFirst(name: name), detail: "")
		return false
	}

	/// The branch menu at another place, with the branches read anew.
	func popUpBranches(from anchor: NSView) {
		afterRefresh = { [weak self, weak anchor] in
			guard let self, let anchor, anchor.window != nil, branchButton.isEnabled,
			      let menu = branchButton.menu?.copy() as? NSMenu else { return }
			menu.removeItem(at: 0) // the title of the pull-down
			menu.popUp(positioning: nil, at: .zero, in: anchor)
		}
		refresh()
	}

	/// The pull-down's first item is its title, then the branches, the current one checked.
	private func updateBranchMenu() {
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
		_ = add(Strings.git.newBranch.withEllipsis, #selector(newBranch(_:)))
		if !branches.local.isEmpty { menu.addItem(.separator()) }
		for name in branches.local {
			add(name, #selector(pickLocal(_:)), name).state = name == state.branch ? .on : .off
		}
		if !branches.remote.isEmpty { menu.addItem(.separator()) }
		for name in branches.remote { _ = add(name, #selector(pickRemote(_:)), name) }
		let others = branches.local.filter { $0 != state.branch }
		if !others.isEmpty, state.branch != nil, !isRebasing {
			menu.addItem(.separator())
			for (title, action) in [(Strings.git.merge, #selector(mergeBranch(_:))),
			                        (Strings.rebase.rebaseOnto, #selector(rebaseBranch(_:))),
			                        (Strings.git.deleteBranch, #selector(deleteBranch(_:)))] {
				let submenu = NSMenu()
				for name in others {
					let item = submenu.addItem(withTitle: name, action: action, keyEquivalent: "")
					item.target = self
					item.representedObject = name
				}
				menu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = submenu
			}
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
		branchButton.menu = menu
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
			perform { $0.merge(name, in: $1) }
		}
	}

	@objc private func deleteBranch(_ sender: NSMenuItem) {
		guard let name = sender.representedObject as? String else { return }
		confirm(Strings.git.deleteBranchQuestion(name: name), detail: Strings.git.deleteBranchDetail,
		        button: Strings.git.deleteBranch, destructive: true) { [weak self] in
			self?.perform { $0.deleteBranch(name, in: $1) }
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
		Task {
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
				perform { $0.rebase(onto: name, in: $1) }
			}
		}
	}

	@objc private func continueRebase(_ sender: Any?) {
		guard saveProject() else { return }
		perform { $0.rebase(.continue, in: $1) }
	}

	@objc private func skipRebase(_ sender: Any?) {
		confirm(Strings.rebase.skipQuestion, detail: Strings.rebase.skipDetail, button: Strings.rebase.skip, destructive: true) { [weak self] in
			guard let self, saveProject() else { return }
			perform { $0.rebase(.skip, in: $1) }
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

	/// Git › Cherry-Pick…
	/// Windows that run Git close when the project goes back to Restricted Mode.
	private func closeCommandWindows() {
		let windows = [stashWindow?.window, cherryPickWindow?.window, rebaseWindow?.window] + hunkWindows.values.map(\.window)
		for window in windows { window?.close() }
	}

	@objc func showCherryPick(_ sender: Any?) {
		guard project.isTrusted, isRepository, !busy, let root, let current = state.branch,
		      !isMerging, !isCherryPicking, !isRebasing else { return }
		let others = branches.local.filter { $0 != current }
		guard !others.isEmpty else { return show(Strings.cherryPick.noBranches, detail: "") }
		if let cherryPickWindow { return cherryPickWindow.window.makeKeyAndOrderFront(nil) }
		let picker = CherryPickWindow(root: root, current: current, branches: others)
		picker.onPick = { [weak self] hashes in
			guard let self, saveProject() else { return }
			perform { $0.cherryPick(hashes, in: $1) }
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
			perform { $0.rebase(since: base, plan: plan, in: $1) }
		}
		editor.onClose = { [weak self] in self?.rebaseWindow = nil }
		rebaseWindow = editor
	}

	@objc private func pickLocal(_ sender: NSMenuItem) {
		guard let name = sender.representedObject as? String, name != state.branch, saveProject() else { return }
		perform { $0.switchBranch(name, in: $1) }
	}

	@objc private func pickRemote(_ sender: NSMenuItem) {
		guard let name = sender.representedObject as? String, saveProject() else { return }
		perform { $0.trackBranch(name, in: $1) }
	}

	@objc func newBranch(_ sender: Any?) {
		guard let window = view.window, project.isTrusted, isRepository, !busy else { return }
		let alert = NSAlert()
		alert.messageText = Strings.git.newBranch
		alert.informativeText = Strings.git.newBranchDetail
		let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
		field.setAccessibilityLabel(Strings.git.branchName)
		field.placeholderString = Strings.git.branchName
		alert.accessoryView = field
		alert.addButton(withTitle: Strings.git.createBranch)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = field
		alert.beginSheetModal(for: window) { [weak self] response in
			let name = field.stringValue.trimmingCharacters(in: .whitespaces)
			// Git itself refuses a name it cannot use.
			guard response == .alertFirstButtonReturn, !name.isEmpty, let self, saveProject() else { return }
			perform { $0.createBranch(name, in: $1) }
		}
	}

	/// Git › Stash Changes…: puts the local changes aside, with a message.
	@objc func stashChanges(_ sender: Any?) {
		guard let window = view.window, project.isTrusted, isRepository, !busy else { return }
		let alert = NSAlert()
		alert.messageText = Strings.stash.stashChanges
		alert.informativeText = Strings.stash.detail
		let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
		field.placeholderString = Strings.stash.message
		field.setAccessibilityLabel(Strings.stash.message)
		let untracked = NSButton(checkboxWithTitle: Strings.stash.includeUntracked, target: nil, action: nil)
		let stack = NSStackView(views: [field, untracked])
		stack.orientation = .vertical
		stack.alignment = .leading
		stack.frame.size = NSSize(width: 300, height: 56)
		alert.accessoryView = stack
		alert.addButton(withTitle: Strings.stash.stash)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = field
		alert.beginSheetModal(for: window) { [weak self] response in
			guard response == .alertFirstButtonReturn, let self, saveProject() else { return }
			let message = field.stringValue.trimmingCharacters(in: .whitespaces), all = untracked.state == .on
			perform { $0.stashPush(message: message, includeUntracked: all, in: $1) }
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

	@objc private func discard(_ sender: Any?) {
		let changes = targetChanges.filter(\.canDiscard)
		guard let window = view.window, !changes.isEmpty else { return }
		let alert = NSAlert()
		alert.messageText = changes.count == 1 ? Strings.git.discardQuestion(name: changes[0].path)
			: Strings.git.discardSeveralQuestion(count: changes.count)
		alert.informativeText = Strings.git.discardDetail
		alert.addButton(withTitle: Strings.git.discard).hasDestructiveAction = true
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { [weak self] response in
			// Saved first, so the copy in the Trash is what the editor shows.
			guard response == .alertFirstButtonReturn, let self, save(changes) else { return }
			perform { git, root -> Result<Void, GitFailure> in
				for change in changes {
					if case .failure(let failure) = git.discard(change, in: root) { return .failure(failure) }
				}
				return .success(())
			}
		}
	}

	private func report(_ failure: GitFailure) {
		// The end of a long hook output says what went wrong.
		let lines = failure.message.split(separator: "\n", omittingEmptySubsequences: false).suffix(20)
		show(Strings.git.failed, detail: lines.joined(separator: "\n"))
	}

	private func show(_ title: String, detail: String) {
		guard let window = view.window ?? NSApp.keyWindow else { return }
		let alert = NSAlert()
		alert.messageText = title
		alert.informativeText = detail
		alert.beginSheetModal(for: window)
	}

	// MARK: Rows

	/// The selected files, a selected folder stands for the files in it.
	private var selectedChanges: [GitChange] {
		var seen = Set<String>()
		return table.selectedRowIndexes.compactMap { table.item(atRow: $0) as? GitNode }
			.flatMap(\.changes).filter { seen.insert($0.path).inserted }
	}

	/// The rows a context menu acts on: the selection when clicked inside it.
	private var targetChanges: [GitChange] {
		let clicked = table.clickedRow
		guard clicked >= 0, !table.selectedRowIndexes.contains(clicked),
		      let node = table.item(atRow: clicked) as? GitNode else { return selectedChanges }
		return node.changes
	}

	func menuNeedsUpdate(_ menu: NSMenu) {
		menu.removeAllItems()
		let changes = targetChanges
		guard !changes.isEmpty else { return }
		menu.autoenablesItems = false
		func add(_ title: String, _ action: Selector, enabled: Bool = true) {
			let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
			item.target = self
			item.isEnabled = enabled
		}
		let single = changes.count == 1 ? changes[0] : nil
		if let single, single.kind == .conflicted {
			add(Strings.conflict.resolveMenu.withEllipsis, #selector(resolveConflictItem(_:)), enabled: !busy)
		}
		add(Strings.git.showDiff, #selector(showDiffItem(_:)), enabled: single != nil)
		add(Strings.git.openFile, #selector(openFileItem(_:)), enabled: single.map { $0.kind != .deleted } ?? false)
		menu.addItem(.separator())
		add(Strings.git.stage, #selector(stageItem(_:)), enabled: !busy && changes.contains { $0.staging != .full })
		add(Strings.git.unstage, #selector(unstageItem(_:)), enabled: !busy && changes.contains { $0.staging != .none })
		add(Strings.hunks.menu.withEllipsis, #selector(hunksItem(_:)),
		    enabled: !busy && single.map { $0.kind != .conflicted && $0.kind != .untracked && !$0.isSubmodule && !$0.path.hasSuffix("/") } == true)
		menu.addItem(.separator())
		add(Strings.git.discard.withEllipsis, #selector(discard(_:)), enabled: !busy && changes.contains(where: \.canDiscard))
	}

	@objc private func stageItem(_ sender: Any?) { stage(targetChanges.filter { $0.staging != .full }) }
	@objc private func unstageItem(_ sender: Any?) { unstage(targetChanges.filter { $0.staging != .none }) }
	@objc private func hunksItem(_ sender: Any?) {
		guard project.isTrusted, let root, let change = targetChanges.first, save([change]) else { return }
		if let open = hunkWindows[change.path] { return open.window.makeKeyAndOrderFront(nil) }
		let hunks = StageHunksWindow(root: root, path: change.path)
		hunks.prepare = { [weak self] in self?.save([change]) ?? false }
		hunks.onChange = { [weak self] in self?.refresh() }
		hunks.onClose = { [weak self] in self?.hunkWindows[change.path] = nil }
		hunkWindows[change.path] = hunks
	}
	@objc private func resolveConflictItem(_ sender: Any?) { targetChanges.first.map(resolveConflict) }

	/// The text of a file for the conflict window, nil for a missing, binary or huge one.
	private func conflictText(_ url: URL) -> String? {
		if let open = FileDocument.document(for: url) { return open.text.rope.string }
		guard let data = BoundedRead.data(url, limit: 8 << 20), !data.prefix(8000).contains(0) else { return nil }
		return (try? FileDocument.load(url))?.text.rope.string
	}

	/// Two columns of choices with the result between them, or the whole file from one side
	/// when it has no markers to work with (binary, deleted by one side).
	private func resolveConflict(_ change: GitChange) {
		guard project.isTrusted, !busy, let root, change.kind == .conflicted, save([change]) else { return }
		let url = root.appendingPathComponent(change.path), path = change.path
		guard let text = conflictText(url), let segments = MergeConflicts.parse(text.components(separatedBy: "\n")),
		      segments.contains(where: { if case .conflict = $0 { true } else { false } }) else {
			let alert = NSAlert()
			alert.messageText = Strings.conflict.cannotSplit
			alert.informativeText = Strings.conflict.cannotSplitDetail
			alert.addButton(withTitle: Strings.conflict.keepOurs)
			alert.addButton(withTitle: Strings.conflict.keepTheirs)
			alert.addButton(withTitle: Strings.common.cancel)
			switch alert.runModal() {
			case .alertFirstButtonReturn: perform { $0.resolve(path, keeping: .ours, in: $1) }
			case .alertSecondButtonReturn: perform { $0.resolve(path, keeping: .theirs, in: $1) }
			default: break
			}
			return
		}
		let name = (path as NSString).lastPathComponent
		let conflict = ConflictWindow(name: name, segments: segments) { [weak self] result in
			guard let self else { return false }
			// The file must still be the one the choices were made on.
			guard self.conflictText(url) == text else {
				let alert = NSAlert()
				alert.messageText = Strings.conflict.changedMeanwhile
				alert.runModal()
				return false
			}
			do {
				try FileDocument.replace(in: url) { [(0..<$0.byteCount, result)] }
				if let open = FileDocument.document(for: url), !open.autoSave() { throw CocoaError(.fileWriteUnknown) }
			} catch {
				NSSound.beep()
				return false
			}
			self.perform { $0.stage([path], in: $1) }
			return true
		}
		conflict.onClose = { [weak self, weak conflict] in self?.conflictWindows.removeAll { $0 === conflict } }
		conflictWindows.append(conflict)
	}

	@objc private func showDiffItem(_ sender: Any?) { targetChanges.first.map(showDiff) }

	@objc private func openFileItem(_ sender: Any?) {
		guard let root, let change = targetChanges.first, let app = NSApp.delegate as? AppDelegate else { return }
		app.open(root.appendingPathComponent(change.path), from: project)
	}

	@objc private func rowOpened(_ sender: Any?) {
		guard let node = table.item(atRow: table.clickedRow) as? GitNode else { return }
		if let change = node.change {
			if change.kind == .conflicted { resolveConflict(change) } else { showDiff(change) }
		} else if table.isItemExpanded(node) {
			table.collapseItem(node)
		} else {
			table.expandItem(node)
		}
	}

	private func showDiff() {
		let nodes = table.selectedRowIndexes.compactMap { table.item(atRow: $0) as? GitNode }
		nodes.compactMap(\.change).first.map(showDiff)
	}

	/// HEAD against the file in the editor or on disk, nil for a binary or huge file.
	private func diffTexts(_ change: GitChange) async -> (before: String, after: String)? {
		guard project.isTrusted, let root, !change.path.hasSuffix("/"), !change.isSubmodule else { return nil }
		let file = root.appendingPathComponent(change.path)
		let editor = change.kind == .deleted ? nil : FileDocument.document(for: file)?.text.rope.string
		guard let git = await ToolsModel.shared.gitTool(), project.isTrusted else { return nil }
		let (old, new) = await Task.detached(priority: .userInitiated) {
			(git.headContents(path: change.original ?? change.path, in: root), try? Data(contentsOf: file))
		}.value
		let limit = 8 << 20
		func text(_ data: Data?) -> String? {
			guard let data else { return "" }
			guard data.count <= limit, !data.prefix(8000).contains(0) else { return nil }
			return TextFile.load(data).text
		}
		guard let before = text(old), let after = editor ?? text(new) else { return nil }
		return (LineChanges.lines(before).joined(separator: "\n"), LineChanges.lines(after).joined(separator: "\n"))
	}

	private func showDiff(_ change: GitChange) {
		guard project.isTrusted, let root, !change.path.hasSuffix("/"), !change.isSubmodule else { return }
		let file = root.appendingPathComponent(change.path)
		Task {
			guard let texts = await diffTexts(change) else { return show(Strings.git.noDiff, detail: "") }
			let compare = CompareWindow(title: file.lastPathComponent, old: texts.before, new: texts.after,
			                            oldLabel: Strings.git.committed, newLabel: Strings.git.working)
			compare.onClose = { [weak owner = self, weak compare] in owner?.compareWindows.removeAll { $0 === compare } }
			compareWindows.append(compare)
		}
	}

	/// The changes of the one selected file, next to the list.
	private func showInlineDiff() {
		diffToken += 1
		let token = diffToken
		let changes = selectedChanges
		guard changes.count == 1, let change = changes.first else {
			diffView.string = ""
			showSideBySide(nil)
			return
		}
		addDiffMode()
		Task {
			let texts = await diffTexts(change)
			guard token == diffToken else { return }
			let fits = texts.map { $0.before.utf8.count + $0.after.utf8.count <= CompareWindow.sideBySideLimit } ?? false
			if UserDefaults.standard.bool(forKey: Self.sideBySideKey), fits, let texts { return showSideBySide(texts) }
			showSideBySide(nil)
			if let texts {
				diffView.textStorage?.setAttributedString(CompareWindow.diff(old: texts.before, new: texts.after,
				                                                             oldLabel: Strings.git.committed, newLabel: Strings.git.working))
			} else {
				diffView.string = Strings.git.noDiff
			}
			diffView.scrollToBeginningOfDocument(nil)
		}
	}

	/// Shows the two texts next to each other in place of the unified diff, which nil brings back.
	private func showSideBySide(_ texts: (before: String, after: String)?) {
		diffScroll.isHidden = texts != nil
		sideBySide?.isHidden = texts == nil
		guard let texts else { return }
		let shown = sideBySide ?? {
			let made = SideBySideView(oldLabel: Strings.git.committed, newLabel: Strings.git.working)
			made.translatesAutoresizingMaskIntoConstraints = false
			view.addSubview(made)
			NSLayoutConstraint.activate([
				made.topAnchor.constraint(equalTo: diffScroll.topAnchor),
				made.leadingAnchor.constraint(equalTo: diffScroll.leadingAnchor),
				made.trailingAnchor.constraint(equalTo: diffScroll.trailingAnchor),
				made.bottomAnchor.constraint(equalTo: diffScroll.bottomAnchor),
			])
			sideBySide = made
			return made
		}()
		shown.isHidden = false
		shown.show(old: texts.before, new: texts.after)
		shown.scrollOrigin = .zero
	}

	@objc private func diffModeChanged(_ sender: NSButton) {
		UserDefaults.standard.set(sender.state == .on, forKey: Self.sideBySideKey)
		showInlineDiff()
	}

	func outlineViewSelectionDidChange(_ notification: Notification) {
		if !rebuilding { showInlineDiff() }
	}

	// MARK: Table

	private func reloadTree(selecting selected: Set<String>) {
		tree = GitNode.tree(state.changes)
		rebuilding = true
		table.reloadData()
		for node in tree { expand(node) }
		rebuilding = false
		func rows(_ node: GitNode) -> [Int] {
			let own = node.change.map { selected.contains($0.path) } == true ? [table.row(forItem: node)] : []
			return own + node.children.flatMap(rows)
		}
		table.selectRowIndexes(IndexSet(tree.flatMap(rows).filter { $0 >= 0 }), byExtendingSelection: false)
		fitColumn()
		showInlineDiff()
	}

	@objc private func listResized() { fitColumn() }

	/// The column as wide as the longest row, so a long name scrolls sideways.
	private func fitColumn() {
		guard let column = table.tableColumns.first else { return }
		var widest: CGFloat = 0
		for row in 0..<table.numberOfRows {
			guard let node = table.item(atRow: row) as? GitNode else { continue }
			let indent = CGFloat(table.level(forItem: node) + 1) * table.indentationPerLevel
			widest = max(widest, indent + 8 + 16 + 2 + MinorMetrics.iconSize + 4 + Self.label(node).size().width + 12)
		}
		let width = max(widest, listScroll.contentSize.width)
		if column.width != width { column.width = width }
	}

	private static let font = MinorMetrics.list.font

	/// The name of a row with its note: the number of files of a folder, the old name of a rename.
	private static func label(_ node: GitNode) -> NSAttributedString {
		guard let change = node.change else {
			let text = NSMutableAttributedString(string: node.name, attributes: [.font: font])
			text.append(NSAttributedString(string: "  \(node.changes.count)",
			                               attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
			return text
		}
		let color: NSColor = switch change.kind {
		case .modified: .labelColor
		default: look(change.kind).2
		}
		let text = NSMutableAttributedString(string: node.name, attributes: [.font: font, .foregroundColor: color])
		if let original = change.original {
			text.append(NSAttributedString(string: "  ← " + original,
			                               attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
		}
		return text
	}

	private func expand(_ node: GitNode) {
		guard !node.children.isEmpty, !collapsed.contains(node.path) else { return }
		table.expandItem(node)
		node.children.forEach(expand)
	}

	func outlineViewItemDidCollapse(_ notification: Notification) {
		guard !rebuilding, let node = notification.userInfo?["NSObject"] as? GitNode else { return }
		collapsed.insert(node.path)
	}

	func outlineViewItemDidExpand(_ notification: Notification) {
		guard !rebuilding, let node = notification.userInfo?["NSObject"] as? GitNode else { return }
		collapsed.remove(node.path)
	}

	func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
		(item as? GitNode)?.children.count ?? tree.count
	}

	func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
		(item as? GitNode)?.children[index] ?? tree[index]
	}

	func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
		!((item as? GitNode)?.children.isEmpty ?? true)
	}

	func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
		guard let node = item as? GitNode else { return nil }
		let id = NSUserInterfaceItemIdentifier("ChangeRow")
		let cell = outlineView.makeView(withIdentifier: id, owner: self) as? GitChangeCell ?? GitChangeCell(id)
		cell.check.target = self
		cell.check.action = #selector(toggle(_:))
		cell.check.state = switch node.staging {
		case .none: .off
		case .partial: .mixed
		case .full: .on
		}
		cell.check.isEnabled = !busy
		FileIcon.show(node.name, isDirectory: node.change == nil, in: cell.icon)
		cell.textField?.attributedStringValue = Self.label(node)
		guard let change = node.change else {
			cell.check.setAccessibilityLabel(Strings.git.inCommit(name: node.path))
			cell.textField?.setAccessibilityLabel(node.path)
			cell.toolTip = node.path
			return cell
		}
		let (_, kind, _) = Self.look(change.kind)
		cell.check.setAccessibilityLabel(Strings.git.inCommit(name: change.path))
		cell.textField?.setAccessibilityLabel(kind + ", " + change.path)
		cell.toolTip = kind + ": " + change.path
		return cell
	}

	private static func look(_ kind: GitChange.Kind) -> (String, String, NSColor) {
		switch kind {
		case .modified: ("M", Strings.git.modified, .systemBlue)
		case .added: ("A", Strings.git.added, .systemGreen)
		case .deleted: ("D", Strings.git.deleted, .secondaryLabelColor)
		case .renamed: ("R", Strings.git.renamed, .systemPurple)
		case .untracked: ("?", Strings.git.untracked, .systemGreen)
		case .conflicted: ("!", Strings.git.conflicted, .systemRed)
		}
	}
}

/// A folder or a changed file in the tree of changes.
final class GitNode {
	var name: String
	var path: String
	let change: GitChange?
	var children: [GitNode] = []

	init(name: String, path: String, change: GitChange? = nil) {
		self.name = name
		self.path = path
		self.change = change
	}

	/// The changed files in this node and below it.
	var changes: [GitChange] { change.map { [$0] } ?? children.flatMap(\.changes) }

	var staging: GitChange.Staging {
		let all = changes
		if all.allSatisfy({ $0.staging == .full }) { return .full }
		return all.allSatisfy { $0.staging == .none } ? .none : .partial
	}

	/// Folders first, then files by name, a folder holding only one folder is joined with it.
	static func tree(_ changes: [GitChange]) -> [GitNode] {
		let root = GitNode(name: "", path: "")
		for change in changes {
			let isFolder = change.path.hasSuffix("/")
			let parts = change.path.split(separator: "/").map(String.init)
			guard let last = parts.last else { continue }
			var parent = root
			for (i, part) in parts.dropLast().enumerated() {
				let path = parts[...i].joined(separator: "/")
				if let existing = parent.children.first(where: { $0.change == nil && $0.path == path }) {
					parent = existing
				} else {
					let node = GitNode(name: part, path: path)
					parent.children.append(node)
					parent = node
				}
			}
			parent.children.append(GitNode(name: isFolder ? last + "/" : last, path: change.path, change: change))
		}
		func finish(_ node: GitNode) {
			node.children.sort {
				let (a, b) = ($0.change == nil, $1.change == nil)
				return a != b ? a : $0.name.localizedStandardCompare($1.name) == .orderedAscending
			}
			for child in node.children where child.change == nil {
				while child.children.count == 1, let only = child.children.first, only.change == nil {
					child.name += "/" + only.name
					child.path = only.path
					child.children = only.children
				}
				finish(child)
			}
		}
		finish(root)
		return root.children
	}
}

/// A check box and the file.
final class GitChangeCell: NSTableCellView {
	let check = NSButton(checkboxWithTitle: "", target: nil, action: nil)
	let icon = NSImageView()

	init(_ id: NSUserInterfaceItemIdentifier) {
		super.init(frame: .zero)
		identifier = id
		check.allowsMixedState = true
		check.controlSize = .small
		let text = NSTextField(labelWithString: "")
		text.lineBreakMode = .byClipping // the column is as wide as the longest name
		text.alignment = .left
		text.setContentHuggingPriority(.defaultLow, for: .horizontal)
		check.setContentHuggingPriority(.required, for: .horizontal)
		check.setContentCompressionResistancePriority(.required, for: .horizontal)
		icon.imageScaling = .scaleProportionallyDown
		textField = text
		for v in [check, icon, text] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			addSubview(v)
		}
		NSLayoutConstraint.activate([
			check.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
			check.centerYAnchor.constraint(equalTo: centerYAnchor),
			icon.leadingAnchor.constraint(equalTo: check.trailingAnchor, constant: 2),
			icon.centerYAnchor.constraint(equalTo: centerYAnchor),
			icon.widthAnchor.constraint(equalToConstant: MinorMetrics.iconSize),
			icon.heightAnchor.constraint(equalToConstant: MinorMetrics.iconSize),
			text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 4),
			text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
			text.centerYAnchor.constraint(equalTo: centerYAnchor),
		])
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }
}
