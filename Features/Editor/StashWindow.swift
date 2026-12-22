import AppKit

/// Git › Stashes…: the stashes of the repository with the change of each, to apply, pop
/// or drop.
@MainActor
final class StashWindow: ListDetailWindow {
	/// Called before a stash is applied, false stops it (unsaved files).
	var prepare: (() -> Bool)?
	/// Called after the repository changed.
	var onChange: (() -> Void)?
	private let root: URL
	private var stashes: [GitStash] = []
	private lazy var buttons = [
		button(Strings.stash.apply, #selector(apply(_:))), button(Strings.stash.pop, #selector(pop(_:))),
		button(Strings.stash.drop, #selector(drop(_:))),
	]

	init(root: URL) {
		self.root = root
		super.init(title: Strings.stash.title, label: Strings.stash.title, empty: Strings.stash.none, listWidth: 240)
		layOut(bottom: NSStackView(views: buttons))
		reload()
		show()
	}

	private func reload() {
		let root = root
		Task {
			guard let git = await ToolsModel.shared.gitTool() else { return }
			stashes = await Task.detached(priority: .userInitiated) { git.stashList(in: root) }.value
			table.reloadData()
			emptyLabel.isHidden = !stashes.isEmpty
			if !stashes.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
			showSelected()
		}
	}

	private var selected: GitStash? { stashes.indices.contains(table.selectedRow) ? stashes[table.selectedRow] : nil }

	override func showSelected() {
		buttons.forEach { $0.isEnabled = selected != nil }
		guard let ref = selected?.ref else { return clearDetail() }
		let root = root
		showPatch { git in (try? git.stashPatch(ref, in: root).get()).map { String(decoding: $0, as: UTF8.self) } }
	}

	private func run(_ action: GitTool.StashAction) {
		guard let ref = selected?.ref, prepare?() ?? true else { return }
		let root = root
		Task {
			guard let git = await ToolsModel.shared.gitTool() else { return }
			let result = await Task.detached(priority: .userInitiated) { git.stash(action, ref, in: root) }.value
			if case .failure(let failure) = result {
				let alert = NSAlert()
				alert.messageText = failure.message.isEmpty ? Strings.stash.failed : failure.message
				alert.runModal()
			}
			onChange?()
			reload()
		}
	}

	@objc private func apply(_ sender: Any?) { run(.apply) }
	@objc private func pop(_ sender: Any?) { run(.pop) }

	@objc private func drop(_ sender: Any?) {
		guard selected != nil else { return }
		let alert = NSAlert()
		alert.messageText = Strings.stash.dropQuestion
		alert.informativeText = Strings.stash.dropDetail
		alert.addButton(withTitle: Strings.stash.drop).hasDestructiveAction = true
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { [weak self] response in
			if response == .alertFirstButtonReturn { self?.run(.drop) }
		}
	}

	override var rowCount: Int { stashes.count }

	override func cell(row: Int) -> NSView? {
		let stash = stashes[row]
		return Self.cell(stash.message, "\(stash.ref)  \(Self.dateFormat.string(from: stash.date))")
	}
}
