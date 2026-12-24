import AppKit

/// Git › Worktrees…: the working copies of the repository, to open one as a project, add or remove it.
/// The detail is what is not committed in the selected one.
@MainActor
final class WorktreesWindow: ListDetailWindow {
	var onOpen: ((URL) -> Void)?
	private let root: URL
	private var worktrees: [GitWorktree] = []
	private lazy var openButton = button(Strings.welcome.open, #selector(openSelected(_:)))
	private lazy var removeButton = button(Strings.worktrees.remove, #selector(remove(_:)))

	init(root: URL) {
		self.root = root
		super.init(title: Strings.worktrees.title, height: 480, label: Strings.worktrees.title, listWidth: 300)
		layOut(bottom: NSStackView(views: [button(Strings.worktrees.add.withEllipsis, #selector(add(_:))), removeButton, openButton]), divider: 320)
		table.target = self
		table.doubleAction = #selector(openSelected(_:))
		showSelected()
		reload()
		show()
	}

	private func reload() {
		let root = root
		Task {
			guard let git = await ToolsModel.shared.gitTool() else { return }
			worktrees = await Task.detached(priority: .userInitiated) { git.worktrees(in: root) }.value
			table.reloadData()
			if !worktrees.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
			showSelected()
		}
	}

	private var selected: GitWorktree? { worktrees.indices.contains(table.selectedRow) ? worktrees[table.selectedRow] : nil }

	private func isOwn(_ worktree: GitWorktree) -> Bool { worktree.path.resolvingSymlinksInPath() == root.resolvingSymlinksInPath() }

	override func showSelected() {
		openButton.isEnabled = selected.map { !$0.isMissing && !isOwn($0) } ?? false
		removeButton.isEnabled = selected.map { !$0.isMain && !isOwn($0) } ?? false
		guard let selected, !selected.isMissing else { return clearDetail() }
		showPatch { git in
			func text(_ arguments: [String]) -> String? {
				git.run(arguments, in: selected.path).flatMap { $0.status == 0 ? String(decoding: $0.stdout, as: UTF8.self) : nil }
			}
			guard let changes = text(["diff", "--no-ext-diff", "--no-textconv", "HEAD"]), let new = text(["ls-files", "--others", "--exclude-standard"]) else { return nil }
			let files = new.split(separator: "\n").map { "  ?? " + $0 + "\n" }.joined()
			return changes.isEmpty && files.isEmpty ? "  " + Strings.worktrees.clean : files + (files.isEmpty ? "" : "\n") + changes
		}
	}

	@objc private func openSelected(_ sender: Any?) {
		if let selected, openButton.isEnabled { onOpen?(selected.path) }
	}

	private func run(_ work: @escaping @Sendable (GitTool, URL) -> Result<Void, GitFailure>) {
		let root = root
		Task {
			guard let git = await ToolsModel.shared.gitTool() else { return }
			if case .failure(let failure) = await Task.detached(priority: .userInitiated, operation: { work(git, root) }).value {
				show(failure)
			}
			reload()
		}
	}

	private func show(_ failure: GitFailure) {
		let alert = NSAlert()
		alert.messageText = failure.message.isEmpty ? Strings.stash.failed : failure.message
		alert.beginSheetModal(for: window)
	}

	@objc private func add(_ sender: Any?) {
		let branch = NSTextField(string: ""), folder = NSTextField(string: "")
		let base = (worktrees.first?.path ?? root).path
		branch.placeholderString = "feature/login"
		folder.placeholderString = base + "-feature-login"
		for (field, label) in [(branch, Strings.worktrees.branch), (folder, Strings.worktrees.folder)] {
			field.keepOnOneLine()
			field.setAccessibilityLabel(label)
			field.widthAnchor.constraint(equalToConstant: 380).isActive = true
		}
		let form = NSGridView(views: [[NSTextField(labelWithString: Strings.worktrees.branch), branch], [NSTextField(labelWithString: Strings.worktrees.folder), folder]])
		form.column(at: 0).xPlacement = .trailing
		form.rowAlignment = .firstBaseline
		form.frame.size = form.fittingSize
		let alert = NSAlert()
		alert.messageText = Strings.worktrees.add
		alert.informativeText = Strings.worktrees.addDetail
		alert.accessoryView = form
		alert.addButton(withTitle: Strings.common.add)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = branch
		alert.beginSheetModal(for: window) { [weak self] response in
			let name = branch.stringValue.trimmingCharacters(in: .whitespaces)
			guard response == .alertFirstButtonReturn, !name.isEmpty else { return }
			let typed = (folder.stringValue.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
			let path = typed.hasPrefix("/") ? typed : base + "-" + (typed.isEmpty ? name : typed).replacing("/", with: "-")
			self?.run { $0.addWorktree(URL(fileURLWithPath: path), branch: name, in: $1) }
		}
	}

	@objc private func remove(_ sender: Any?) {
		guard let selected, removeButton.isEnabled else { return }
		let alert = NSAlert()
		alert.messageText = Strings.worktrees.removeQuestion(name: selected.path.lastPathComponent)
		alert.informativeText = Strings.worktrees.removeDetail
		alert.addButton(withTitle: Strings.worktrees.remove).hasDestructiveAction = true
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { [weak self] response in
			if response == .alertFirstButtonReturn { self?.run { $0.removeWorktree(selected, in: $1) } }
		}
	}

	override var rowCount: Int { worktrees.count }

	override func cell(row: Int) -> NSView? {
		let worktree = worktrees[row]
		let state = worktree.isMissing ? "  ·  " + Strings.worktrees.missing : isOwn(worktree) ? "  ·  " + Strings.worktrees.current : ""
		return Self.cell(worktree.branch ?? worktree.commit, (worktree.path.path as NSString).abbreviatingWithTildeInPath + state)
	}
}
