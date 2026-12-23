import AppKit
import MinorUI

/// Git › Interactive Rebase…: the last commits of the branch, to reorder and to pick, reword,
/// squash, fixup or drop, then replay.
@MainActor
final class RebaseWindow: ListDetailWindow, NSTextViewDelegate {
	/// Called with the commit to replay on, nil for the whole history, and the plan.
	var onStart: ((String?, GitRebaseTodo) -> Void)?
	private let root: URL
	private let upstream: String?
	/// Oldest first, the order of the rebase.
	private var entries: [GitRebaseTodo.Entry] = []
	private var base: String?
	private var pushed = 0
	private var refusal: String?
	private var token = 0
	private let stepper = NSStepper()
	private let countField = NSTextField(labelWithString: "")
	private let message = NSTextView()
	private let messageBox = NSStackView()
	private let notice = NSTextField(wrappingLabelWithString: "")
	private lazy var upButton = button(Strings.interactiveRebase.moveUp, #selector(moveUp(_:)))
	private lazy var downButton = button(Strings.interactiveRebase.moveDown, #selector(moveDown(_:)))
	private lazy var startButton = button(Strings.interactiveRebase.start, #selector(start(_:)))
	private static let actions = GitRebaseTodo.Action.allCases

	init(root: URL, branch: String, upstream: String?, count: Int) {
		self.root = root
		self.upstream = upstream
		super.init(title: Strings.interactiveRebase.title, subtitle: branch, height: 660,
		           label: Strings.interactiveRebase.title, listWidth: 460)
		stepper.minValue = 1
		stepper.maxValue = Double(GitTool.maxRebaseCommits)
		stepper.integerValue = max(1, min(count, GitTool.maxRebaseCommits))
		stepper.target = self
		stepper.action = #selector(countChanged(_:))
		stepper.setAccessibilityLabel(Strings.interactiveRebase.commits)
		let label = NSTextField(labelWithString: Strings.interactiveRebase.commits)
		let top = NSStackView(views: [label, countField, stepper])
		top.spacing = 8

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

		startButton.keyEquivalent = "\r"
		notice.textColor = .secondaryLabelColor
		notice.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		let bottom = NSStackView(views: [upButton, downButton, notice, startButton])
		bottom.spacing = 10
		notice.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		// Takes the free room, so Start stays at the right edge.
		notice.setContentHuggingPriority(.init(1), for: .horizontal)

		layOut(top: top, extra: messageBox, bottom: bottom, bottomFills: true)
		reload()
		show()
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
			let found = await Task.detached(priority: .userInitiated) { () -> (String?, Result<[GitCommit], GitRebaseRefusal>, Int) in
				// Without a commit before them they are all.
				let out = try? git.checked(["rev-parse", "--verify", "-q", "HEAD~\(count)^{commit}"], in: root).get()
				let base = out.map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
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
				if base == nil {
					stepper.maxValue = Double(entries.count)
					countField.stringValue = String(entries.count)
				}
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
		case .nothingLeft: Strings.interactiveRebase.nothingLeft
		default: Strings.interactiveRebase.none
		}
	}

	private var plan: GitRebaseTodo { GitRebaseTodo(entries: entries, isWholeHistory: base == nil) }

	private func update() {
		let problem = refusal == nil ? plan.problem : nil
		notice.stringValue = refusal ?? problem.map(Self.text) ?? ""
		startButton.isEnabled = refusal == nil && problem == nil && !entries.isEmpty
		let row = table.selectedRow
		upButton.isEnabled = row > 0
		downButton.isEnabled = row >= 0 && row < entries.count - 1
	}

	override func showSelected() {
		update()
		let row = table.selectedRow
		guard entries.indices.contains(row) else {
			messageBox.isHidden = true
			return clearDetail()
		}
		let entry = entries[row]
		messageBox.isHidden = entry.action != .reword
		if entry.action == .reword { message.string = entry.message }
		let (root, hash) = (root, entry.hash)
		showPatch { try? $0.show(hash, in: root).get() }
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
		guard refusal == nil, plan.problem == nil else { return }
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

	// MARK: Table

	override var rowCount: Int { entries.count }

	override func cell(row: Int) -> NSView? {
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
		return Self.cell(stack, textField: subject)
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
