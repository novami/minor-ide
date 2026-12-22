import AppKit

/// Git › Cherry-Pick…: the commits of another branch that this one does not have, to take
/// over one by one.
@MainActor
final class CherryPickWindow: ListDetailWindow {
	/// Called with the hashes of the chosen commits, oldest first.
	var onPick: (([String]) -> Void)?
	private let root: URL
	private let current: String
	private var commits: [GitCommit] = []
	private let branchPopup = NSPopUpButton(frame: .zero, pullsDown: false)
	private lazy var pickButton = button(Strings.cherryPick.pick, #selector(pick(_:)))

	init(root: URL, current: String, branches: [String]) {
		self.root = root
		self.current = current
		super.init(title: Strings.cherryPick.title, subtitle: current, label: Strings.cherryPick.title,
		           empty: Strings.cherryPick.none, listWidth: 280)
		branchPopup.addItems(withTitles: branches)
		branchPopup.target = self
		branchPopup.action = #selector(branchChanged(_:))
		branchPopup.setAccessibilityLabel(Strings.cherryPick.fromBranch)
		table.allowsMultipleSelection = true
		layOut(top: NSStackView(views: [NSTextField(labelWithString: Strings.cherryPick.fromBranch), branchPopup]), bottom: pickButton)
		reload()
		show()
	}

	@objc private func branchChanged(_ sender: Any?) { reload() }

	private func reload() {
		guard let branch = branchPopup.titleOfSelectedItem else { return }
		let root = root
		Task {
			guard let git = await ToolsModel.shared.gitTool() else { return }
			let found = await Task.detached(priority: .userInitiated) { try? git.missingCommits(from: branch, in: root).get() }.value
			guard branch == branchPopup.titleOfSelectedItem else { return }
			commits = found ?? []
			table.reloadData()
			emptyLabel.isHidden = !commits.isEmpty
			if !commits.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
			showSelected()
		}
	}

	override func showSelected() {
		pickButton.isEnabled = !table.selectedRowIndexes.isEmpty
		guard commits.indices.contains(table.selectedRow) else { return clearDetail() }
		let hash = commits[table.selectedRow].hash, root = root
		showPatch { try? $0.show(hash, in: root).get() }
	}

	@objc private func pick(_ sender: Any?) {
		// The list is newest first, a cherry-pick has to go in the order they were made.
		let hashes = table.selectedRowIndexes.sorted(by: >).map { commits[$0].hash }
		guard !hashes.isEmpty else { return }
		let alert = NSAlert()
		alert.messageText = Strings.cherryPick.question(branch: current)
		alert.informativeText = Strings.cherryPick.detail
		alert.addButton(withTitle: Strings.cherryPick.pick)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { [weak self] response in
			guard response == .alertFirstButtonReturn, let self else { return }
			onPick?(hashes)
			window.close()
		}
	}

	override var rowCount: Int { commits.count }

	override func cell(row: Int) -> NSView? {
		let commit = commits[row]
		return Self.cell(commit.subject, "\(commit.shortHash)  \(commit.author)  \(Self.dateFormat.string(from: commit.date))")
	}
}
