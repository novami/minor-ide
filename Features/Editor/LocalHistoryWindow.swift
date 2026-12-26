import AppKit
import MinorUI

/// File › Local History…: versions kept when the file was saved, each compared with the
/// editor's text. Restore puts the chosen version into the editor as one undoable step.
/// Above them are the changes of several files of the project, as renames, which are taken back as a whole.
@MainActor
final class LocalHistoryWindow: ListDetailWindow, NSMenuDelegate {
	private enum Row {
		case title(String)
		case change(ChangeHistory.Change)
		case version(LocalHistory.Version)
	}

	let document: FileDocument
	private let project: Project?
	private var rows: [Row] = []
	private lazy var buttons = [
		button(Strings.localHistory.nameVersion.withEllipsis, #selector(nameVersion(_:))),
		button(Strings.localHistory.sideBySide, #selector(sideBySide(_:))),
		button(Strings.localHistory.restoreThisVersion, #selector(restore(_:))),
	]
	private lazy var revertButton = button(Strings.localHistory.undoChange, #selector(revertSelected(_:)))
	private var compareWindow: CompareWindow?
	private static let maxFiles = 100

	private static let relativeDateFormat: DateFormatter = {
		let f = DateFormatter()
		f.dateStyle = .medium
		f.timeStyle = .medium
		f.doesRelativeDateFormatting = true // Today, Yesterday
		return f
	}()

	init(document: FileDocument, project: Project? = nil) {
		self.document = document
		self.project = project
		super.init(title: document.url?.lastPathComponent ?? "", subtitle: Strings.menu.localHistory,
		           label: Strings.localHistory.savedVersions, empty: Strings.localHistory.empty, listWidth: 220)
		layOut(bottom: NSStackView(views: [revertButton] + buttons), divider: 270)
		let menu = NSMenu()
		menu.delegate = self
		menu.autoenablesItems = false
		table.menu = menu
		reload()
		show()
	}

	private func reload(selecting id: UUID? = nil) {
		let changes = project.flatMap { project in FileDocument.history.map { ChangeHistory($0).changes(under: project.url) } } ?? []
		let versions = document.versions
		rows = changes.isEmpty ? [] : [.title(Strings.localHistory.changesOfProject)] + changes.map(Row.change)
		if !versions.isEmpty { rows += (changes.isEmpty ? [] : [.title(Strings.localHistory.savedVersions)]) + versions.map(Row.version) }
		table.reloadData()
		emptyLabel.isHidden = !rows.isEmpty
		split.isHidden = rows.isEmpty
		let first = rows.firstIndex { row in
			switch row {
			case .title: false
			case .change(let change): id == change.id
			case .version: id == nil
			}
		} ?? rows.firstIndex { if case .title = $0 { false } else { true } }
		if let first { table.selectRowIndexes([first], byExtendingSelection: false) }
		showSelected()
	}

	private var selected: LocalHistory.Version? {
		if rows.indices.contains(table.selectedRow), case .version(let version) = rows[table.selectedRow] { version } else { nil }
	}

	private func change(at row: Int) -> ChangeHistory.Change? {
		if rows.indices.contains(row), case .change(let change) = rows[row] { change } else { nil }
	}

	/// The name of the file, and how the selected version and the editor's text are called in a comparison.
	private func labels(of version: LocalHistory.Version) -> (name: String, old: String, new: String) {
		let name = document.url?.lastPathComponent ?? ""
		return (name, "\(name) (\(Self.relativeDateFormat.string(from: version.date)))", Strings.common.inEditor(name: name))
	}

	override func showSelected() {
		let change = change(at: table.selectedRow)
		buttons.forEach { ($0.isEnabled, $0.isHidden) = (selected != nil, change != nil) }
		revertButton.isHidden = change == nil
		if let change {
			revertButton.title = title(of: change)
			return show(change)
		}
		guard let version = selected, let old = document.text(of: version) else { return clearDetail() }
		let labels = labels(of: version)
		detail.textStorage?.setAttributedString(CompareWindow.diff(
			old: old, new: document.text.rope.string, oldLabel: labels.old, newLabel: labels.new))
		detail.scrollToBeginningOfDocument(nil)
	}

	// MARK: Changes of several files

	private func title(of change: ChangeHistory.Change) -> String { change.isUndone ? Strings.localHistory.redoChange : Strings.localHistory.undoChange }

	/// Every file of the change with what was different, a taken back one as it would be made again.
	private func show(_ change: ChangeHistory.Change) {
		let text = NSMutableAttributedString()
		for file in change.files.prefix(Self.maxFiles) {
			let url = URL(fileURLWithPath: file.path), moved = change.moves.first { $0.from == file.path }?.to
			let old = NavigationController.path(url, root: project?.url), new = moved.map { NavigationController.path(URL(fileURLWithPath: $0), root: project?.url) } ?? old
			if text.length > 0 { text.append(NSAttributedString(string: "\n")) }
			text.append(change.isUndone ? CompareWindow.diff(old: file.after, new: file.before, oldLabel: new, newLabel: old)
				: CompareWindow.diff(old: file.before, new: file.after, oldLabel: old, newLabel: new))
		}
		detail.textStorage?.setAttributedString(text)
		detail.scrollToBeginningOfDocument(nil)
	}

	@objc private func revertSelected(_ sender: Any?) { change(at: table.selectedRow).map(revert) }

	@objc private func revertClicked(_ sender: NSMenuItem) { change(at: sender.tag).map(revert) }

	private func revert(_ change: ChangeHistory.Change) {
		if let problem = WorkspaceEditor.revert(WorkspaceChange(change), isRedo: change.isUndone) { WorkspaceEditor.report(problem, in: window) }
		reload(selecting: change.id)
	}

	func menuNeedsUpdate(_ menu: NSMenu) {
		menu.removeAllItems()
		guard let change = change(at: table.clickedRow) else { return }
		let item = NSMenuItem(title: title(of: change), action: #selector(revertClicked(_:)), keyEquivalent: "")
		item.target = self
		item.tag = table.clickedRow
		menu.addItem(item)
	}

	// MARK: Versions

	@objc private func sideBySide(_ sender: Any?) {
		guard let version = selected, let old = document.text(of: version) else { return }
		let labels = labels(of: version)
		compareWindow?.window.close()
		compareWindow = CompareWindow(title: labels.name, old: old, new: document.text.rope.string,
		                              oldLabel: labels.old, newLabel: labels.new, onRevert: CompareSources.editorRevert(document))
	}

	@objc private func nameVersion(_ sender: Any?) {
		guard let version = selected else { return }
		let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
		field.keepOnOneLine()
		field.stringValue = version.label ?? ""
		let alert = NSAlert()
		alert.messageText = Strings.localHistory.nameVersionPrompt
		alert.informativeText = Strings.localHistory.nameVersionDetail
		alert.accessoryView = field
		alert.addButton(withTitle: Strings.common.save)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = field
		guard alert.runModal() == .alertFirstButtonReturn else { return }
		let row = table.selectedRow
		FileDocument.history?.setLabel(field.stringValue, for: version)
		reload()
		table.selectRowIndexes([row], byExtendingSelection: false)
	}

	@objc private func restore(_ sender: Any?) {
		guard let version = selected else { return }
		document.restore(version)
		showSelected() // now identical to the editor
	}

	// MARK: Table

	override var rowCount: Int { rows.count }

	@objc func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
		switch rows[row] {
		case .title: 26
		case .change: MinorMetrics.twoLineList.rowHeight
		case .version(let version): MinorMetrics.twoLineList.rowHeight + (version.label == nil ? 0 : 16)
		}
	}

	@objc func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
		if case .title = rows[row] { false } else { true }
	}

	override func cell(row: Int) -> NSView? {
		switch rows[row] {
		case .title(let title):
			let field = NSTextField(labelWithString: title)
			field.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
			field.textColor = .secondaryLabelColor
			field.lineBreakMode = .byTruncatingMiddle
			return Self.cell(NSStackView(views: [field]), textField: field)
		case .change(let change):
			let count = Set(change.files.map(\.path) + change.moves.map(\.from)).count
			var info = Self.relativeDateFormat.string(from: change.date) + " · " + Strings.localHistory.fileCount(count: count)
			if change.isUndone { info += " · " + Strings.localHistory.undone }
			return Self.cell(change.title, info)
		case .version(let version):
			return Self.cell(Self.relativeDateFormat.string(from: version.date),
			                 ByteCountFormatter.string(fromByteCount: Int64(version.size), countStyle: .file), heading: version.label)
		}
	}
}
