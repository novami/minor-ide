import AppKit
import MinorUI

/// Git: a section of the bottom panel with the changed files, each checked when it is in the
/// next commit, the commit message, the branches, and fetch, pull and push. Nothing runs in
/// Restricted Mode.
@MainActor
final class GitPanel: NSObject, NSTextViewDelegate {
	let view = PanelContentView()
	let project: Project
	let status = NSTextField(labelWithString: "")
	let table = ActionOutline()
	/// The changes as folders and files, and the folders the user closed.
	var tree: [GitNode] = []
	var collapsed: Set<String> = [GitNode.unversioned]
	var rebuilding = false
	let listScroll = FilledScrollView()
	/// The width of the longest row of the list.
	var widestRow: CGFloat = 0
	private let messageScroll = NSTextView.scrollableTextView()
	/// The preview of the selected change, and what stands there without one.
	var preview: CommitDiffView?
	let previewArea = NSView()
	/// The preview in a window of its own, and the window's content.
	var previewWindow: NSWindow?
	let windowArea = NSView()
	private static let listWidthKey = "GitListWidth"
	private lazy var listWidth: NSLayoutConstraint = {
		let saved = UserDefaults.standard.double(forKey: Self.listWidthKey)
		let width = listScroll.widthAnchor.constraint(equalToConstant: saved >= Self.minListWidth ? saved : 320)
		width.priority = .defaultHigh
		return width
	}()
	private static let minListWidth: CGFloat = 180
	let previewNote = NSTextField(wrappingLabelWithString: "")
	/// Documents the preview could not save are kept, so no typed text is lost.
	var unsaved: [FileDocument] = []
	/// Runs once the next refresh has finished.
	var afterRefresh: (() -> Void)?
	var branchClicks = 0
	var diffToken = 0
	private lazy var message = messageScroll.documentView as? NSTextView ?? NSTextView()
	private let amend = NSButton(checkboxWithTitle: Strings.git.amend, target: nil, action: nil)
	private let commitButton = NSButton(title: Strings.git.commit, target: nil, action: nil)
	private let stageAllButton = NSButton(title: Strings.git.stageAll, target: nil, action: nil)
	private let unstageAllButton = NSButton(title: Strings.git.unstageAll, target: nil, action: nil)
	let branchButton = NSPopUpButton(frame: .zero, pullsDown: true)
	private let fetchButton = NSButton(title: Strings.git.fetch, target: nil, action: nil)
	private let pullButton = NSButton(title: Strings.git.pull, target: nil, action: nil)
	private let pushButton = NSButton(title: Strings.git.push, target: nil, action: nil)
	private let cancelButton = NSButton(title: Strings.common.cancel, target: nil, action: nil)
	let conflictBar = ConflictBar()
	var branches = GitBranches()

	var root: URL?
	var state = GitStatus()
	var isRepository = false
	private var hasGit = true
	/// What Git said when the status could not be read.
	private(set) var statusFailure: String?
	/// A command that changes the repository is running.
	var busy = false
	/// The command that can be cancelled and what the status says meanwhile.
	private(set) var running: (title: String, token: CancelToken?)?
	var refreshing = false
	private var refreshAgain = false
	/// Files changed while the window was covered.
	private var missedChanges = false
	/// Longer where Git is slow, so that it does not run all the time.
	private var pause: TimeInterval = 0.5
	private var refreshPending = false
	var pending: (() -> Void)?
	/// The message written before Amend replaced it.
	private var ownMessage = ""
	var compareWindows: [CompareWindow] = []
	var conflictWindows: [ConflictWindow] = []
	var stashWindow: StashWindow?
	var pullRequestsWindow: PullRequestsWindow?
	var actionsWindow: ActionsWindow?
	var worktreesWindow: WorktreesWindow?
	var remotesWindow: RemotesWindow?
	var cherryPickWindow: CherryPickWindow?
	var rebaseWindow: RebaseWindow?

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
		NotificationCenter.default.addObserver(self, selector: #selector(windowUncovered(_:)), name: NSWindow.didChangeOcclusionStateNotification, object: nil)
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
		                         (cancelButton, #selector(cancelCommand(_:))),
		                         (conflictBar.next, #selector(conflictNext(_:))), (conflictBar.abort, #selector(abortOperation(_:)))] {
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
		let buttons = NSStackView(views: [branchButton, fetchButton, pullButton, pushButton, cancelButton])
		buttons.spacing = 6
		let header = NSStackView(views: [buttons, conflictBar])
		header.orientation = .vertical
		header.alignment = .leading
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
		// A low panel grows for this section, it would have no room for a single file.
		let listRoom = list.heightAnchor.constraint(greaterThanOrEqualToConstant: 72)
		listRoom.priority = .defaultHigh
		NSLayoutConstraint.activate([
			header.topAnchor.constraint(equalTo: view.topAnchor, constant: 6),
			header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
			header.trailingAnchor.constraint(equalTo: list.trailingAnchor),
			buttons.trailingAnchor.constraint(lessThanOrEqualTo: header.trailingAnchor),
			conflictBar.widthAnchor.constraint(equalTo: header.widthAnchor),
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
			listRoom,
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
		running?.token?.cancel()
		actionsWindow?.window.close()
		previewWindow?.close()
		closePreview(note: "")
	}

	// MARK: Status

	/// Reads the status once per burst of file events, and only while the panel is on screen
	/// (it reads again when shown).
	func filesChanged() {
		guard let window = view.window, !refreshPending else { return }
		// Nobody looks at a covered or minimized window.
		guard window.occlusionState.contains(.visible) else { return missedChanges = true }
		refreshPending = true
		DispatchQueue.main.asyncAfter(deadline: .now() + pause) { [weak self] in
			self?.refreshPending = false
			self?.refresh()
		}
	}

	@objc private func windowUncovered(_ note: Notification) {
		guard missedChanges, let window = view.window, note.object as? NSWindow === window, window.occlusionState.contains(.visible) else { return }
		missedChanges = false
		filesChanged()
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
			let git = await ToolsModel.shared.gitTool(), started = Date()
			let result = await Task.detached(priority: .userInitiated) { () -> (URL, Result<GitStatus, GitFailure>, GitBranches)? in
				// A repository around the project was never trusted (its config could name programs).
				guard let git, let root = git.repositoryRoot(of: folder), Self.isInside(root, folder) else { return nil }
				return (root, git.status(in: root), git.branches(in: root))
			}.value
			refreshing = false
			pause = min(10, max(0.5, Date().timeIntervalSince(started) * 3))
			if project.isTrusted {
				let shown = state.changes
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
				// The preview is read again, as the text of a file may be another one.
				if state.changes == shown { showPreview() } else { reloadTree(selecting: selected) }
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
		cancelButton.isHidden = running?.token == nil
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
		// With a conflict the button tells what to do about it.
		commitButton.isEnabled = ready && (hasConflict || hasMessage && hasContent && !isRebasing)
		updateConflictBar(enabled: ready)
	}

	var isMerging: Bool { isOpen("MERGE_HEAD") }
	var isCherryPicking: Bool { isOpen("CHERRY_PICK_HEAD") }
	var isRebasing: Bool { isOpen("rebase-merge") || isOpen("rebase-apply") }

	private func isOpen(_ marker: String) -> Bool {
		guard let root, let git = GitHead.gitDirectory(for: root) else { return false }
		return FileManager.default.fileExists(atPath: git.appendingPathComponent(marker).path)
	}

	func textDidChange(_ notification: Notification) { update() }

	// MARK: Commands

	/// Runs a command that changes the repository, shows its failure and reads the status again.
	/// With a title its progress is shown over the window, at once when it reaches a server.
	func perform<T: Sendable>(title: String? = nil, _ command: @escaping @Sendable (GitTool, URL) -> Result<T, GitFailure>,
	                          success: ((T) -> Void)? = nil, remote: CancelToken? = nil) {
		guard project.isTrusted, !busy, let root else { return }
		busy = true
		if let title { running = (title, nil) }
		update()
		let progress = running.flatMap { running in view.window.map { ProgressSheet(running.title, over: $0, cancel: running.token) } }
		progress?.show(after: remote == nil ? 0.4 : 0)
		Task {
			let git = await ToolsModel.shared.gitTool().map { git in
				var git = git
				if let progress { git.onProgress = { step in Task { @MainActor in progress.update(step.text, percent: step.percent) } } }
				return git
			}
			var result: Result<T, GitFailure>?
			if let git, project.isTrusted {
				let run: @Sendable () -> Result<T, GitFailure> = { command(git, root) }
				result = await Task.detached(priority: .userInitiated, operation: run).value
				// An SSH server not known yet: ask about its key and try once more.
				if let remote, case .failure(let failure) = result, failure.message.contains(SSHPromptAlert.unknownHostKey) {
					progress?.close() // the question about the key comes over the same window
					let addresses = await Task.detached { git.remoteAddresses(in: root) }.value
					if await SSHPromptAlert.trustHosts(of: addresses, environment: git.environment, cancel: remote, over: view.window),
					   project.isTrusted {
						progress?.show(after: 0)
						result = await Task.detached(priority: .userInitiated, operation: run).value
					}
				}
			}
			if case .success = result { progress?.finish() } else { progress?.close() }
			let cancelled = running?.token?.isCancelled == true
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
	func perform<T: Sendable>(_ title: String, reachesRemote: Bool = false,
	                          _ command: @escaping @Sendable (GitTool, URL, CancelToken) -> Result<T, GitFailure>,
	                          success: ((T) -> Void)? = nil) {
		guard project.isTrusted, !busy, root != nil else { return }
		let token = CancelToken()
		running = (title, token)
		perform({ command($0, $1, token) }, success: success, remote: reachesRemote ? token : nil)
	}

	@objc private func cancelCommand(_ sender: Any?) { running?.token?.cancel() }

	/// Git reads the files from disk. False (with a message) when one cannot be saved
	/// without asking.
	func save(_ changes: [GitChange]) -> Bool {
		guard let root else { return false }
		for change in changes {
			guard let doc = FileDocument.document(for: root.appendingPathComponent(change.path)),
			      doc.isEdited, !doc.autoSave() else { continue }
			show(Strings.run.saveFirst(name: (change.path as NSString).lastPathComponent), detail: "")
			return false
		}
		return true
	}

	func stage(_ changes: [GitChange]) {
		guard !changes.isEmpty, save(changes) else { return }
		let paths = changes.map(\.path)
		perform { $0.stage(paths, in: $1) }
	}

	func unstage(_ changes: [GitChange]) {
		guard !changes.isEmpty else { return }
		perform { $0.unstage(changes, in: $1) }
	}

	/// A conflicted file is only added one at a time, so it is never marked resolved by
	/// accident, and a new file only when chosen.
	private static func stagesWithAll(_ change: GitChange) -> Bool {
		change.kind != .conflicted && change.kind != .untracked && change.staging != .full
	}

	/// What Stage adds of the chosen files: a conflicted one only when it is the only one chosen.
	static func stageable(_ changes: [GitChange]) -> [GitChange] {
		changes.filter { $0.staging != .full && ($0.kind != .conflicted || changes.count == 1) }
	}

	@objc private func stageAll(_ sender: Any?) {
		stage(state.changes.filter(Self.stagesWithAll))
	}

	@objc private func unstageAll(_ sender: Any?) {
		unstage(state.changes.filter { $0.staging != .none })
	}

	@objc func toggle(_ sender: NSButton) {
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
			stage(Self.stageable(changes))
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
		if refusesCommit() { return }
		let text = message.string.trimmingCharacters(in: .whitespacesAndNewlines)
		let isAmend = amend.state == .on
		guard !text.isEmpty else { return }
		perform(Strings.git.committing, { git, root, cancel in
			git.withoutConflicts(in: root) { git.commit(message: text, amend: isAmend, in: root, cancel: cancel) }
		},
		        success: { [weak self] marked in
		        	guard marked.isEmpty else { self?.refuseMarkers(in: marked); return }
		        	self?.message.string = ""
		        	self?.ownMessage = ""
		        	self?.amend.state = .off
		        })
	}

	private func report(_ failure: GitFailure) {
		// The end of a long hook output says what went wrong.
		let lines = failure.message.split(separator: "\n", omittingEmptySubsequences: false).suffix(20)
		show(Strings.git.failed, detail: lines.joined(separator: "\n"))
	}

	func show(_ title: String, detail: String) {
		guard let window = view.window ?? NSApp.keyWindow else { return }
		let alert = NSAlert()
		alert.messageText = title
		alert.informativeText = detail
		alert.beginSheetModal(for: window)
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
