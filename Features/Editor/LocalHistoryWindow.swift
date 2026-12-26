import AppKit
import MinorUI

/// File › Local History…: versions kept when the file was saved, each compared with the
/// editor's text. Restore puts the chosen version into the editor as one undoable step.
/// Above them are the changes of several files it took part in, as renames and replacements in files. The files of a
/// change are between the list and the comparison, where a whole change, a folder or a file is taken back.
/// For a folder there are only those changes, of everything in it.
@MainActor
final class LocalHistoryWindow: ListDetailWindow, NSMenuDelegate {
	private enum Row {
		case title(String)
		case change(ChangeHistory.Summary)
		case version(LocalHistory.Version)
	}

	/// The file or folder it is about.
	let place: URL
	private let document: FileDocument?
	private let project: Project?
	private let tree = ChangedFilesTree()
	private var root: String { project?.url.stablePath ?? place.deletingLastPathComponent().stablePath }
	private var rows: [Row] = []
	/// The one shown, with its texts.
	private var loaded: ChangeHistory.Change?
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

	convenience init?(document: FileDocument, project: Project?) {
		guard let url = document.url else { return nil }
		self.init(place: url, document: document, project: project)
	}

	/// The history of a folder.
	convenience init(folder: URL, project: Project?) { self.init(place: folder, document: nil, project: project) }

	private init(place: URL, document: FileDocument?, project: Project?) {
		(self.place, self.document, self.project) = (place, document, project)
		super.init(title: place.lastPathComponent, subtitle: Strings.menu.localHistory, label: Strings.localHistory.savedVersions,
		           empty: document == nil ? Strings.localHistory.emptyFolder : Strings.localHistory.empty, listWidth: 280)
		tree.widthAnchor.constraint(greaterThanOrEqualToConstant: 230).isActive = true
		layOut(middle: tree, bottom: NSStackView(views: [revertButton] + buttons), divider: 280)
		window.setContentSize(NSSize(width: 1180, height: 640))
		window.center()
		let menu = NSMenu()
		menu.delegate = self
		menu.autoenablesItems = false
		table.menu = menu
		tree.onSelect = { [weak self] in self?.showChange() }
		tree.onRevert = { [weak self] in self?.revert($0, isRedo: $1) }
		tree.onOpen = { url in (NSApp.delegate as? AppDelegate)?.open(url) }
		reload()
		show()
	}

	private func reload(selecting id: UUID? = nil) {
		loaded = nil
		let changes = FileDocument.history.map { ChangeHistory($0).changes(of: place) } ?? [], versions = document?.versions ?? []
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
		guard rows.indices.contains(row), case .change(let summary) = rows[row] else { return nil }
		if loaded?.id != summary.id { loaded = FileDocument.history.flatMap { ChangeHistory($0).change(summary.id) } }
		return loaded
	}

	/// The name of the file, and how the selected version and the editor's text are called in a comparison.
	private func labels(of version: LocalHistory.Version) -> (name: String, old: String, new: String) {
		let name = place.lastPathComponent
		return (name, "\(name) (\(Self.relativeDateFormat.string(from: version.date)))", Strings.common.inEditor(name: name))
	}

	override func showSelected() {
		let change = change(at: table.selectedRow)
		buttons.forEach { ($0.isEnabled, $0.isHidden) = (selected != nil, change != nil || document == nil) }
		revertButton.isHidden = change == nil
		tree.isHidden = change == nil
		if let change {
			// Asked from a folder or file, that is what is meant first.
			let path = place.stablePath.hasPrefix(root + "/") ? String(place.stablePath.dropFirst(root.count + 1)) : nil
			tree.show(change.files, root: root, selecting: tree.selected?.path ?? path)
			return showChange()
		}
		guard let document, let version = selected, let old = document.text(of: version) else { return clearDetail() }
		let labels = labels(of: version)
		detail.textStorage?.setAttributedString(CompareWindow.diff(
			old: old, new: document.text.rope.string, oldLabel: labels.old, newLabel: labels.new))
		detail.scrollToBeginningOfDocument(nil)
	}

	// MARK: Changes of several files

	/// What is selected in the tree, or all of the change.
	private var chosen: (files: [ChangeHistory.File], name: String?)? {
		guard let change = change(at: table.selectedRow) else { return nil }
		return tree.selected.map { ($0.files, $0.name) } ?? (change.files, nil)
	}

	/// The files with what was different, one that was taken back as it would be made again.
	private func showChange() {
		guard let (files, name) = chosen else { return }
		revertButton.title = ChangedFilesTree.title(isRedo: files.allSatisfy(\.isUndone), ChangedFilesTree.name(name, of: files))
		let text = NSMutableAttributedString()
		func shown(_ path: String) -> String { path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path }
		for file in files.prefix(Self.maxFiles) {
			if file.folder == .itself {
				text.append(CompareWindow.note(shown(file.path) + " → " + shown(file.current)))
				continue
			}
			if text.length > 0 { text.append(NSAttributedString(string: "\n")) }
			text.append(file.isUndone ? CompareWindow.diff(old: file.after, new: file.before, oldLabel: shown(file.current), newLabel: shown(file.path))
				: CompareWindow.diff(old: file.before, new: file.after, oldLabel: shown(file.path), newLabel: shown(file.current)))
		}
		detail.textStorage?.setAttributedString(text)
		detail.scrollToBeginningOfDocument(nil)
	}

	@objc private func revertSelected(_ sender: Any?) {
		guard let files = chosen?.files else { return }
		let isRedo = files.allSatisfy(\.isUndone)
		revert(files.filter { $0.isUndone == isRedo }, isRedo: isRedo)
	}

	private func revert(_ files: [ChangeHistory.File], isRedo: Bool) {
		guard let change = change(at: table.selectedRow) else { return }
		let part = WorkspaceChange(id: change.id, date: change.date, title: change.title, files: change.whole(files).map(WorkspaceChange.File.init))
		if let problem = WorkspaceEditor.revert(part, isRedo: isRedo) { WorkspaceEditor.report(problem, in: window) }
		reload(selecting: change.id)
	}

	func menuNeedsUpdate(_ menu: NSMenu) {
		menu.removeAllItems()
		let row = table.clickedRow
		guard let change = change(at: row) else { return }
		for item in ChangedFilesTree.actions(for: change.files, named: nil, run: { [weak self] files, isRedo in
			self?.table.selectRowIndexes([row], byExtendingSelection: false)
			self?.revert(files, isRedo: isRedo)
		}) { menu.addItem(item) }
	}

	// MARK: Versions

	@objc private func sideBySide(_ sender: Any?) {
		guard let document, let version = selected, let old = document.text(of: version) else { return }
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
		guard let document, let version = selected else { return }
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
			var info = Self.relativeDateFormat.string(from: change.date) + " · " + Strings.localHistory.fileCount(count: change.places.count)
			if change.places.contains(where: \.isUndone) { info += " · " + (change.isUndone ? Strings.localHistory.undone : Strings.localHistory.partlyUndone) }
			return Self.cell(change.title, info)
		case .version(let version):
			return Self.cell(Self.relativeDateFormat.string(from: version.date),
			                 ByteCountFormatter.string(fromByteCount: Int64(version.size), countStyle: .file), heading: version.label)
		}
	}
}
