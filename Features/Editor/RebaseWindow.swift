import AppKit
import MinorUI

/// Git › Interactive Rebase…: the last commits of the branch, to reorder and to pick, reword,
/// squash, fixup or drop, then replay.
@MainActor
final class RebaseWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextViewDelegate {
	let window: NSWindow
	var onClose: (() -> Void)?
	/// Called with the commit to replay on and the plan.
	var onStart: ((String, GitRebaseTodo) -> Void)?
	private let root: URL
	private let upstream: String?
	/// Oldest first, the order of the rebase.
	private var entries: [GitRebaseTodo.Entry] = []
	private var base = ""
	private var pushed = 0
	private var refusal: String?
	private var token = 0
	private let stepper = NSStepper()
	private let countField = NSTextField(labelWithString: "")
	private let table = NSTableView()
	private let detail: NSTextView
	private let message = NSTextView()
	private let messageBox = NSStackView()
	private let notice = NSTextField(wrappingLabelWithString: "")
	private let upButton = NSButton()
	private let downButton = NSButton()
	private let startButton = NSButton()
	private static let actions = GitRebaseTodo.Action.allCases

	init(root: URL, branch: String, upstream: String?, count: Int) {
		self.root = root
		self.upstream = upstream
		window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 660),
		                  styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
		let scroll = NSTextView.scrollableTextView()
		detail = scroll.documentView as? NSTextView ?? NSTextView()
		super.init()
		window.title = Strings.interactiveRebase.title
		window.subtitle = branch
		window.isReleasedWhenClosed = false
		detail.isEditable = false
		detail.textContainerInset = NSSize(width: 6, height: 8)
		detail.setAccessibilityLabel(Strings.compare.comparison)

		stepper.minValue = 1
		stepper.maxValue = Double(GitTool.maxRebaseCommits)
		stepper.integerValue = max(1, min(count, GitTool.maxRebaseCommits))
		stepper.target = self
		stepper.action = #selector(countChanged(_:))
		stepper.setAccessibilityLabel(Strings.interactiveRebase.commits)
		let label = NSTextField(labelWithString: Strings.interactiveRebase.commits)
		let top = NSStackView(views: [label, countField, stepper])
		top.spacing = 8

		table.addTableColumn(NSTableColumn(identifier: .init("commit")))
		table.headerView = nil
		table.style = .sourceList
		MinorMetrics.twoLineList.apply(to: table)
		table.dataSource = self
		table.delegate = self
		table.setAccessibilityLabel(Strings.interactiveRebase.title)
		let list = NSScrollView()
		list.documentView = table
		list.hasVerticalScroller = true
		list.autohidesScrollers = true
		list.drawsBackground = false

		message.isRichText = false
		message.isAutomaticQuoteSubstitutionEnabled = false
		message.isAutomaticDashSubstitutionEnabled = false
		message.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
		message.delegate = self
		message.setAccessibilityLabel(Strings.interactiveRebase.newMessage)
		let messageScroll = NSScrollView()
		messageScroll.documentView = message
		messageScroll.hasVerticalScroller = true
		messageScroll.borderType = .bezelBorder
		messageScroll.heightAnchor.constraint(equalToConstant: 110).isActive = true
		let messageLabel = NSTextField(labelWithString: Strings.interactiveRebase.newMessage)
		messageLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		messageBox.orientation = .vertical
		messageBox.alignment = .leading
		messageBox.addArrangedSubview(messageLabel)
		messageBox.addArrangedSubview(messageScroll)
		messageScroll.widthAnchor.constraint(equalTo: messageBox.widthAnchor).isActive = true
		messageBox.isHidden = true
		let right = NSStackView(views: [scroll, messageBox])
		right.orientation = .vertical
		right.spacing = 8
		right.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 6, right: 6)
		messageBox.widthAnchor.constraint(equalTo: right.widthAnchor, constant: -6).isActive = true

		let split = NSSplitView()
		split.isVertical = true
		split.dividerStyle = .thin
		split.addArrangedSubview(list)
		split.addArrangedSubview(right)
		split.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
		list.widthAnchor.constraint(greaterThanOrEqualToConstant: 460).isActive = true

		upButton.title = Strings.interactiveRebase.moveUp
		upButton.target = self
		upButton.action = #selector(moveUp(_:))
		downButton.title = Strings.interactiveRebase.moveDown
		downButton.target = self
		downButton.action = #selector(moveDown(_:))
		startButton.title = Strings.interactiveRebase.start
		startButton.target = self
		startButton.action = #selector(start(_:))
		startButton.keyEquivalent = "\r"
		for button in [upButton, downButton, startButton] { button.bezelStyle = .push }
		notice.textColor = .secondaryLabelColor
		notice.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		let bottom = NSStackView(views: [upButton, downButton, notice, startButton])
		bottom.spacing = 10
		notice.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		// Takes the free room, so Start stays at the right edge.
		notice.setContentHuggingPriority(.init(1), for: .horizontal)

		let content = NSView()
		for view in [top, split, bottom] as [NSView] {
			view.translatesAutoresizingMaskIntoConstraints = false
			content.addSubview(view)
		}
		NSLayoutConstraint.activate([
			top.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
			top.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
			split.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 10),
			split.leadingAnchor.constraint(equalTo: content.leadingAnchor),
			split.trailingAnchor.constraint(equalTo: content.trailingAnchor),
			bottom.topAnchor.constraint(equalTo: split.bottomAnchor, constant: 12),
			bottom.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
			bottom.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
			bottom.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
		])
		window.contentView = content
		window.delegate = self
		window.center()
		reload()
		window.makeKeyAndOrderFront(nil)
		window.makeFirstResponder(table)
	}

	// MARK: Loading

	@objc private func countChanged(_ sender: Any?) { reload() }

	private func reload() {
		token += 1
		let current = token
		let (root, upstream, count) = (root, upstream, stepper.integerValue)
		countField.stringValue = String(count)
		Task {
			guard let git = await ToolsModel.shared.gitTool() else { return }
			let found = await Task.detached(priority: .userInitiated) { () -> (String, Result<[GitCommit], GitRebaseRefusal>, Int) in
				guard let out = try? git.checked(["rev-parse", "--verify", "-q", "HEAD~\(count)^{commit}"], in: root).get() else {
					return ("", .failure(.noCommits), 0)
				}
				let base = String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
				let pushed = upstream.map { git.pushedCommits(since: base, upstream: $0, in: root) } ?? 0
				return (base, git.rebaseCommits(since: base, in: root), pushed)
			}.value
			guard current == token else { return }
			base = found.0
			pushed = found.2
			switch found.1 {
			case .success(let commits):
				entries = commits.map { GitRebaseTodo.Entry(hash: $0.hash, subject: $0.subject) }
				refusal = nil
			case .failure(let reason):
				entries = []
				refusal = Self.text(reason)
			}
			table.reloadData()
			if !entries.isEmpty { table.selectRowIndexes([entries.count - 1], byExtendingSelection: false) }
			update()
			showSelected()
		}
	}

	private static func text(_ reason: GitRebaseRefusal) -> String {
		switch reason {
		case .hasMerges: Strings.interactiveRebase.hasMerges
		case .inProgress: Strings.interactiveRebase.inProgress
		case .detached: Strings.interactiveRebase.detached
		case .tooMany: Strings.interactiveRebase.tooMany(count: GitTool.maxRebaseCommits)
		default: Strings.interactiveRebase.none
		}
	}

	private static func text(_ problem: GitRebaseTodo.Problem) -> String {
		switch problem {
		case .nothingToSquashInto: Strings.interactiveRebase.nothingToSquashInto
		case .emptyMessage: Strings.interactiveRebase.emptyMessage
		default: Strings.interactiveRebase.none
		}
	}

	private var plan: GitRebaseTodo { GitRebaseTodo(entries: entries) }

	private func update() {
		let problem = refusal == nil ? plan.problem : nil
		notice.stringValue = refusal ?? problem.map(Self.text) ?? ""
		startButton.isEnabled = refusal == nil && problem == nil && !entries.isEmpty
		let row = table.selectedRow
		upButton.isEnabled = row > 0
		downButton.isEnabled = row >= 0 && row < entries.count - 1
	}

	private func showSelected() {
		update()
		let row = table.selectedRow
		guard entries.indices.contains(row) else {
			detail.string = ""
			messageBox.isHidden = true
			return
		}
		let entry = entries[row]
		messageBox.isHidden = entry.action != .reword
		if entry.action == .reword { message.string = entry.message }
		let (root, hash) = (root, entry.hash)
		Task {
			guard let git = await ToolsModel.shared.gitTool() else { return }
			let text = await Task.detached(priority: .userInitiated) { try? git.show(hash, in: root).get() }.value
			guard table.selectedRow == row, entries.indices.contains(row), entries[row].hash == hash else { return }
			detail.textStorage?.setAttributedString(GitHistoryWindow.colored(text ?? ""))
			detail.scrollToBeginningOfDocument(nil)
		}
	}

	// MARK: Changes

	@objc private func actionChanged(_ sender: NSPopUpButton) {
		let row = sender.tag
		guard entries.indices.contains(row), Self.actions.indices.contains(sender.indexOfSelectedItem) else { return }
		entries[row].action = Self.actions[sender.indexOfSelectedItem]
		table.selectRowIndexes([row], byExtendingSelection: false)
		if entries[row].action == .reword, entries[row].message.isEmpty {
			// The message to edit starts as the commit's own.
			let (root, hash) = (root, entries[row].hash)
			Task {
				guard let git = await ToolsModel.shared.gitTool() else { return }
				let text = await Task.detached(priority: .userInitiated) { git.message(of: hash, in: root) }.value
				guard let index = entries.firstIndex(where: { $0.hash == hash }), entries[index].message.isEmpty else { return }
				entries[index].message = text ?? entries[index].subject
				if table.selectedRow == index { message.string = entries[index].message }
				update()
			}
		}
		showSelected()
	}

	func textDidChange(_ notification: Notification) {
		guard entries.indices.contains(table.selectedRow) else { return }
		entries[table.selectedRow].message = message.string
		update()
	}

	@objc private func moveUp(_ sender: Any?) { move(by: -1) }

	@objc private func moveDown(_ sender: Any?) { move(by: 1) }

	private func move(by step: Int) {
		let row = table.selectedRow, target = row + step
		guard entries.indices.contains(row), entries.indices.contains(target) else { return }
		entries.swapAt(row, target)
		table.reloadData()
		table.selectRowIndexes([target], byExtendingSelection: false)
		update()
	}

	@objc private func start(_ sender: Any?) {
		guard refusal == nil, plan.problem == nil, !base.isEmpty else { return }
		let alert = NSAlert()
		alert.messageText = Strings.interactiveRebase.question
		alert.informativeText = Strings.interactiveRebase.detail
			+ (pushed > 0 ? "\n\n" + Strings.interactiveRebase.pushedDetail(count: pushed) : "")
		alert.addButton(withTitle: Strings.interactiveRebase.start).hasDestructiveAction = pushed > 0
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { [weak self] response in
			guard response == .alertFirstButtonReturn, let self else { return }
			onStart?(base, plan)
			window.close()
		}
	}

	func windowWillClose(_ notification: Notification) { onClose?() }

	// MARK: Table

	func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

	func tableViewSelectionDidChange(_ notification: Notification) { showSelected() }

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		let entry = entries[row]
		let popup = NSPopUpButton(frame: .zero, pullsDown: false)
		popup.addItems(withTitles: Self.actions.map(Self.title))
		popup.selectItem(at: Self.actions.firstIndex(of: entry.action) ?? 0)
		popup.tag = row
		popup.target = self
		popup.action = #selector(actionChanged(_:))
		popup.controlSize = .small
		popup.setAccessibilityLabel(entry.subject)
		// The same width in every row, wide enough for the longest translation.
		popup.widthAnchor.constraint(equalToConstant: 230).isActive = true
		let subject = NSTextField(labelWithString: entry.subject)
		subject.font = MinorMetrics.twoLineList.font
		subject.lineBreakMode = .byTruncatingTail
		subject.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		if entry.action == .drop { subject.textColor = .secondaryLabelColor }
		let hash = NSTextField(labelWithString: String(entry.hash.prefix(8)))
		hash.font = MinorMetrics.list.codeFont
		hash.textColor = .secondaryLabelColor
		let stack = NSStackView(views: [popup, hash, subject])
		stack.spacing = 8
		let cell = NSTableCellView()
		stack.translatesAutoresizingMaskIntoConstraints = false
		cell.addSubview(stack)
		NSLayoutConstraint.activate([
			stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
			stack.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -6),
			stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
		])
		cell.textField = subject
		return cell
	}

	private static func title(_ action: GitRebaseTodo.Action) -> String {
		switch action {
		case .pick: Strings.interactiveRebase.actionPick
		case .reword: Strings.interactiveRebase.actionReword
		case .squash: Strings.interactiveRebase.actionSquash
		case .fixup: Strings.interactiveRebase.actionFixup
		case .drop: Strings.interactiveRebase.actionDrop
		}
	}
}
