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
	private var collapsed: Set<String> = [GitNode.unversioned]
	private var rebuilding = false
	private let listScroll = FilledScrollView()
	private let messageScroll = NSTextView.scrollableTextView()
	/// The preview of the selected change, and what stands there without one.
	private var preview: CommitDiffView?
	private let previewArea = NSView()
	/// The preview in a window of its own, and the window's content.
	private var previewWindow: NSWindow?
	private let windowArea = NSView()
	private static let listWidthKey = "GitListWidth"
	private lazy var listWidth: NSLayoutConstraint = {
		let saved = UserDefaults.standard.double(forKey: Self.listWidthKey)
		let width = listScroll.widthAnchor.constraint(equalToConstant: saved >= Self.minListWidth ? saved : 320)
		width.priority = .defaultHigh
		return width
	}()
	private static let minListWidth: CGFloat = 180
	private let previewNote = NSTextField(wrappingLabelWithString: "")
	/// Documents the preview could not save are kept, so no typed text is lost.
	private var unsaved: [FileDocument] = []
	/// Runs once the next refresh has finished.
	private var afterRefresh: (() -> Void)?
	private var diffToken = 0
	private lazy var message = messageScroll.documentView as? NSTextView ?? NSTextView()
	private let amend = NSButton(checkboxWithTitle: Strings.git.amend, target: nil, action: nil)
	private let commitButton = NSButton(title: Strings.git.commit, target: nil, action: nil)
	private let stageAllButton = NSButton(title: Strings.git.stageAll, target: nil, action: nil)
	private let unstageAllButton = NSButton(title: Strings.git.unstageAll, target: nil, action: nil)
	private let branchButton = NSPopUpButton(frame: .zero, pullsDown: true)
	private let fetchButton = NSButton(title: Strings.git.fetch, target: nil, action: nil)
	private let pullButton = NSButton(title: Strings.git.pull, target: nil, action: nil)
	private let pushButton = NSButton(title: Strings.git.push, target: nil, action: nil)
	private let cancelButton = NSButton(title: Strings.common.cancel, target: nil, action: nil)
	private var branches = GitBranches()

	private var root: URL?
	private var state = GitStatus()
	private var isRepository = false
	private var hasGit = true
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
	private(set) var remotesWindow: RemotesWindow?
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
		list.borderType = .bezelBorder // same frame as the message field below
		list.drawsBackground = false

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
		                         (stageAllButton, #selector(stageAll(_:))), (unstageAllButton, #selector(unstageAll(_:))),
		                         (fetchButton, #selector(fetch(_:))),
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
		for (button, symbol) in [(fetchButton, MenuIcons.fetch), (pullButton, "arrow.down.to.line"),
		                         (pushButton, "arrow.up.to.line"), (stageAllButton, "plus.square"),
		                         (unstageAllButton, "minus.square"), (commitButton, "checkmark")] {
			button.image = MenuIcons.image(symbol)
			button.imagePosition = .imageLeading
		}
		let header = NSStackView(views: [branchButton, fetchButton, pullButton, pushButton, cancelButton])
		header.spacing = 6

		let handle = ListResizeHandle()
		handle.onDrag = { [weak self] delta in self?.resizeList(by: delta) }
		handle.onEnd = { [weak self] in
			guard let self else { return }
			UserDefaults.standard.set(listWidth.constant, forKey: Self.listWidthKey)
		}
		for v in [header, status, stageAllButton, unstageAllButton, list, text, amend, commitButton, previewArea, handle] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			view.addSubview(v)
		}
		NSLayoutConstraint.activate([
			header.topAnchor.constraint(equalTo: view.topAnchor, constant: 6),
			header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
			header.trailingAnchor.constraint(lessThanOrEqualTo: list.trailingAnchor),
			branchButton.widthAnchor.constraint(lessThanOrEqualToConstant: 240),
			status.centerYAnchor.constraint(equalTo: stageAllButton.centerYAnchor),
			status.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
			status.trailingAnchor.constraint(lessThanOrEqualTo: unstageAllButton.leadingAnchor, constant: -8),
			unstageAllButton.centerYAnchor.constraint(equalTo: stageAllButton.centerYAnchor),
			unstageAllButton.trailingAnchor.constraint(equalTo: stageAllButton.leadingAnchor, constant: -4),
			stageAllButton.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 6),
			stageAllButton.trailingAnchor.constraint(equalTo: list.trailingAnchor),
			list.topAnchor.constraint(equalTo: stageAllButton.bottomAnchor, constant: 6),
			list.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
			listWidth,
			list.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.7),
			handle.leadingAnchor.constraint(equalTo: list.trailingAnchor),
			handle.widthAnchor.constraint(equalToConstant: 8),
			handle.topAnchor.constraint(equalTo: view.topAnchor),
			handle.bottomAnchor.constraint(equalTo: view.bottomAnchor),
			list.bottomAnchor.constraint(equalTo: text.topAnchor, constant: -6),
			text.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
			text.trailingAnchor.constraint(equalTo: list.trailingAnchor),
			text.heightAnchor.constraint(equalToConstant: 40), // two lines
			text.bottomAnchor.constraint(equalTo: commitButton.topAnchor, constant: -6),
			previewArea.topAnchor.constraint(equalTo: view.topAnchor, constant: 6),
			previewArea.leadingAnchor.constraint(equalTo: list.trailingAnchor, constant: 8),
			previewArea.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
			previewArea.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -6),
			amend.leadingAnchor.constraint(equalTo: text.leadingAnchor),
			amend.centerYAnchor.constraint(equalTo: commitButton.centerYAnchor),
			amend.trailingAnchor.constraint(lessThanOrEqualTo: commitButton.leadingAnchor, constant: -8),
			commitButton.trailingAnchor.constraint(equalTo: text.trailingAnchor),
			commitButton.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -6),
		])
		previewNote.textColor = .secondaryLabelColor
		previewNote.alignment = .center
		previewNote.translatesAutoresizingMaskIntoConstraints = false
		previewArea.addSubview(previewNote)
		NSLayoutConstraint.activate([
			previewNote.centerXAnchor.constraint(equalTo: previewArea.centerXAnchor),
			previewNote.centerYAnchor.constraint(equalTo: previewArea.centerYAnchor),
			previewNote.widthAnchor.constraint(lessThanOrEqualTo: previewArea.widthAnchor),
		])
	}

	/// The file list gets `delta` wider (narrower when negative), at least wide enough for its buttons
	/// and at most so wide that the preview keeps some room.
	private func resizeList(by delta: CGFloat) {
		let room = max(Self.minListWidth, view.bounds.width - 360)
		listWidth.constant = min(max(Self.minListWidth, listWidth.constant + delta), room)
	}

	/// Puts the keyboard focus on the commit message.
	func focus() { view.window?.makeFirstResponder(message) }

	/// Stops a running command when the project closes.
	func stop() {
		running?.token.cancel()
		previewWindow?.close()
		closePreview(note: "")
	}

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
				hasGit = git != nil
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
				DispatchQueue.main.async { after() }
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
			status.stringValue = hasGit ? Strings.git.noRepository : Strings.clone.gitNotInstalled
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
		stageAllButton.isEnabled = ready && state.changes.contains(where: Self.stagesWithAll)
		unstageAllButton.isEnabled = ready && state.changes.contains { $0.staging != .none }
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
	                                  success: ((T) -> Void)? = nil, remote: CancelToken? = nil) {
		guard project.isTrusted, !busy, let root else { return }
		busy = true
		update()
		Task {
			let git = await ToolsModel.shared.gitTool()
			var result: Result<T, GitFailure>?
			if let git, project.isTrusted {
				let run: @Sendable () -> Result<T, GitFailure> = { command(git, root) }
				result = await Task.detached(priority: .userInitiated, operation: run).value
				// An SSH server not known yet: ask about its key and try once more.
				if let remote, case .failure(let failure) = result, failure.message.contains(SSHPromptAlert.unknownHostKey) {
					let addresses = await Task.detached { git.remoteAddresses(in: root) }.value
					if await SSHPromptAlert.trustHosts(of: addresses, environment: git.environment, cancel: remote, over: view.window),
					   project.isTrusted {
						result = await Task.detached(priority: .userInitiated, operation: run).value
					}
				}
			}
			let cancelled = running?.token.isCancelled == true
			busy = false
			running = nil
			switch result {
			case .success(let value): success?(value)
			case .failure(let failure): if !cancelled { report(failure) }
			case nil: break
			}
			update()
			project.refreshGitHead()
			project.refreshSyncCounts()
			refresh()
		}
	}

	/// A command that may take long, with Cancel and `title` as the status.
	private func perform<T: Sendable>(_ title: String, reachesRemote: Bool = false,
	                                  _ command: @escaping @Sendable (GitTool, URL, CancelToken) -> Result<T, GitFailure>,
	                                  success: ((T) -> Void)? = nil) {
		guard project.isTrusted, !busy, root != nil else { return }
		let token = CancelToken()
		running = (title, token)
		perform({ command($0, $1, token) }, success: success, remote: reachesRemote ? token : nil)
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

	/// A conflicted file is only added one at a time, so it is never marked resolved by
	/// accident, and a new file only when chosen.
	private static func stagesWithAll(_ change: GitChange) -> Bool {
		change.kind != .conflicted && change.kind != .untracked && change.staging != .full
	}

	@objc private func stageAll(_ sender: Any?) {
		stage(state.changes.filter(Self.stagesWithAll))
	}

	@objc private func unstageAll(_ sender: Any?) {
		unstage(state.changes.filter { $0.staging != .none })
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
		        success: { [weak self] _ in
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
		perform(Strings.git.fetching, reachesRemote: true) { $0.fetch(in: $1, cancel: $2) }
	}

	@objc func pull(_ sender: Any?) {
		guard saveProject() else { return }
		perform(Strings.git.pulling, reachesRemote: true) { $0.pull(in: $1, cancel: $2) }
	}

	@objc func push(_ sender: Any?) {
		var publish: (remote: String, branch: String)?
		// Without a remote or a branch Git says what is missing.
		if state.upstream == nil, let remote = publishRemote, let branch = state.branch { publish = (remote, branch) }
		let target = publish
		perform(Strings.git.pushing, reachesRemote: true) { $0.push(publish: target, in: $1, cancel: $2) }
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
			perform(Strings.git.pushing, reachesRemote: true) { $0.push(branch, to: remote, branch: name, setUpstream: setUpstream, in: $1, cancel: $2) }
		}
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
			// Under the button, not over it.
			menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.isFlipped ? anchor.bounds.maxY + 4 : -4), in: anchor)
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
			perform { $0.merge(name, in: $1) }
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
		let windows = [stashWindow?.window, remotesWindow?.window, cherryPickWindow?.window, rebaseWindow?.window, previewWindow]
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
		menu.addItem(.separator())
		add(Strings.git.discard.withEllipsis, #selector(discard(_:)), enabled: !busy && changes.contains(where: \.canDiscard))
		menu.addItem(.separator())
		add(Strings.server.uploadToServer.withEllipsis, #selector(uploadItems(_:)))
		MenuIcons.apply(to: menu)
	}

	@objc private func uploadItems(_ sender: Any?) { upload(targetChanges) }

	/// Git › Upload Changed Files…
	@objc func uploadChanges(_ sender: Any?) { upload(state.changes) }

	/// A renamed file still has its earlier name on the server.
	private func upload(_ changes: [GitChange]) {
		guard project.isTrusted, let root, let window = view.window else { return }
		let files = changes.flatMap { change in
			[UploadFilesSheet.File(path: change.path, isUntracked: change.kind == .untracked)] + (change.original.map { [.init(path: $0)] } ?? [])
		}
		UploadFilesSheet.present(files, in: root, project: project, over: window)
	}

	@objc private func stageItem(_ sender: Any?) { stage(targetChanges.filter { $0.staging != .full }) }
	@objc private func unstageItem(_ sender: Any?) { unstage(targetChanges.filter { $0.staging != .none }) }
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

	/// The one selected file, next to the list.
	private func showPreview() {
		diffToken += 1
		let token = diffToken
		let changes = selectedChanges
		var change = changes.count == 1 ? changes[0] : nil
		// Typing may undo the whole change: the file stays open while it is being edited.
		if changes.isEmpty, project.isTrusted, preview?.isEditing == true { change = preview?.change }
		guard let change, project.isTrusted, let root, !change.path.hasSuffix("/"), !change.isSubmodule else {
			return closePreview(note: "")
		}
		Task { [self] in
			guard let git = await ToolsModel.shared.gitTool(), project.isTrusted else { return }
			let stage = await Task.detached(priority: .userInitiated) { git.partialStage(of: change, in: root) }.value
			guard token == diffToken, project.isTrusted else { return }
			guard let stage else { return closePreview(note: Strings.git.noDiff) }
			let shown: CommitDiffView
			if let preview, preview.change.path == change.path, preview.change.kind == change.kind || preview.isEditing {
				shown = preview
			} else {
				shown = openPreview(change, file: root.appendingPathComponent(change.path))
			}
			shown.onToggle = { [weak self] region in
				guard let self, save([change]) else { return }
				perform { $0.toggle(region, of: change, in: $1) }
			}
			shown.onChoose = { [weak self] lines, region in
				guard let self, save([change]) else { return }
				perform { $0.choose(lines, of: region, of: change, in: $1) }
			}
			shown.show(stage, selectable: change.kind != .conflicted && !busy)
		}
	}

	private func openPreview(_ change: GitChange, file: URL) -> CommitDiffView {
		closePreview(note: "")
		let made = CommitDiffView(change: change, file: file)
		made.onSaved = { [weak self] in
			self?.showPreview()
			self?.filesChanged()
		}
		made.onPopOut = previewWindow == nil ? { [weak self] in self?.popOutPreview() } : nil
		place(made, in: previewWindow == nil ? previewArea : windowArea)
		previewWindow?.title = file.lastPathComponent
		preview = made
		return made
	}

	private func place(_ made: CommitDiffView, in area: NSView) {
		made.removeFromSuperview()
		made.translatesAutoresizingMaskIntoConstraints = false
		area.addSubview(made)
		NSLayoutConstraint.activate([
			made.topAnchor.constraint(equalTo: area.topAnchor),
			made.leadingAnchor.constraint(equalTo: area.leadingAnchor),
			made.trailingAnchor.constraint(equalTo: area.trailingAnchor),
			made.bottomAnchor.constraint(equalTo: area.bottomAnchor),
		])
	}

	/// The preview of the chosen file in a window of its own, which follows the choice in the list.
	private func popOutPreview() {
		guard let preview, previewWindow == nil else { return }
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
		                      styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
		window.isReleasedWhenClosed = false
		window.minSize = NSSize(width: 600, height: 300)
		window.title = preview.change.path.split(separator: "/").last.map(String.init) ?? preview.change.path
		windowArea.translatesAutoresizingMaskIntoConstraints = true
		windowArea.autoresizingMask = [.width, .height]
		let content = NSView()
		window.contentView = content
		windowArea.frame = content.bounds.insetBy(dx: 8, dy: 8)
		content.addSubview(windowArea)
		window.delegate = self
		previewWindow = window
		place(preview, in: windowArea)
		preview.onPopOut = nil
		previewNote.stringValue = Strings.git.inWindow
		window.center()
		window.makeKeyAndOrderFront(nil)
	}

	private func closePreview(note: String) {
		previewNote.stringValue = note.isEmpty && previewWindow != nil ? Strings.git.inWindow : note
		unsaved.removeAll { !$0.isEdited }
		if let preview, !preview.close(), let document = preview.document { unsaved.append(document) }
		preview = nil
	}

	func outlineViewSelectionDidChange(_ notification: Notification) {
		if !rebuilding { showPreview() }
	}

	// MARK: Table

	private func reloadTree(selecting selected: Set<String>) {
		tree = GitNode.grouped(state.changes)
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
		showPreview()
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
			text.append(NSAttributedString(string: "  ·  " + Strings.common.fileCount(count: node.changes.count),
			                               attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
			return text
		}
		let color = look(change.kind).2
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
			cell.check.setAccessibilityLabel(Strings.git.inCommit(name: node.name))
			let path = node.path.hasPrefix(GitNode.unversioned) ? node.path == GitNode.unversioned ? node.name
				: String(node.path.dropFirst(GitNode.unversioned.count)) : node.path
			cell.textField?.setAccessibilityLabel(path)
			cell.toolTip = path
			return cell
		}
		let (_, kind, _) = Self.look(change.kind)
		cell.check.setAccessibilityLabel(Strings.git.inCommit(name: change.path))
		cell.textField?.setAccessibilityLabel(kind + ", " + change.path)
		cell.toolTip = kind + ": " + change.path
		return cell
	}

	static func look(_ kind: GitChange.Kind) -> (String, String, NSColor) {
		switch kind {
		case .modified: ("M", Strings.git.modified, .systemBlue)
		case .added: ("A", Strings.git.added, .systemGreen)
		case .deleted: ("D", Strings.git.deleted, .systemGray)
		case .renamed: ("R", Strings.git.renamed, .systemPurple)
		case .untracked: ("?", Strings.git.untracked, .systemRed)
		case .conflicted: ("!", Strings.git.conflicted, .systemOrange)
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

	/// The path of the group of files Git does not track yet, and the start of its folders'.
	static let unversioned = "\u{1}"

	/// The changes Git tracks, then the others in a group of their own at the bottom.
	static func grouped(_ changes: [GitChange]) -> [GitNode] {
		let untracked = changes.filter { $0.kind == .untracked }
		var nodes = tree(changes.filter { $0.kind != .untracked })
		guard !untracked.isEmpty else { return nodes }
		let group = GitNode(name: Strings.git.unversioned, path: unversioned)
		group.children = tree(untracked)
		func mark(_ node: GitNode) {
			guard node.change == nil else { return }
			node.path = unversioned + node.path
			node.children.forEach(mark)
		}
		group.children.forEach(mark)
		nodes.append(group)
		return nodes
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

extension GitPanel: NSWindowDelegate {
	/// The preview goes back beside the list.
	func windowWillClose(_ notification: Notification) {
		guard let window = notification.object as? NSWindow, window === previewWindow else { return }
		previewWindow = nil
		window.delegate = nil
		if let preview {
			place(preview, in: previewArea)
			preview.onPopOut = { [weak self] in self?.popOutPreview() }
		}
		previewNote.stringValue = ""
	}
}

/// The thin strip at the right edge of the file list that is dragged to change its width.
private final class ListResizeHandle: NSView {
	var onDrag: ((CGFloat) -> Void)?
	var onEnd: (() -> Void)?
	private var last: CGFloat = 0

	override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }

	override func mouseDown(with event: NSEvent) { last = event.locationInWindow.x }

	override func mouseDragged(with event: NSEvent) {
		let x = event.locationInWindow.x
		onDrag?(x - last)
		last = x
	}

	override func mouseUp(with event: NSEvent) { onEnd?() }
}
