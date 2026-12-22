import AppKit
import MinorUI

/// File › Local History…: versions kept when the file was saved, each compared with the
/// editor's text. Restore puts the chosen version into the editor as one undoable step.
@MainActor
final class LocalHistoryWindow: ListDetailWindow {
	let document: FileDocument
	private var versions: [LocalHistory.Version] = []
	private lazy var buttons = [
		button(Strings.localHistory.nameVersion.withEllipsis, #selector(nameVersion(_:))),
		button(Strings.localHistory.sideBySide, #selector(sideBySide(_:))),
		button(Strings.localHistory.restoreThisVersion, #selector(restore(_:))),
	]
	private var compareWindow: CompareWindow?

	private static let relativeDateFormat: DateFormatter = {
		let f = DateFormatter()
		f.dateStyle = .medium
		f.timeStyle = .medium
		f.doesRelativeDateFormatting = true // Today, Yesterday
		return f
	}()

	init(document: FileDocument) {
		self.document = document
		super.init(title: document.url?.lastPathComponent ?? "", subtitle: Strings.menu.localHistory,
		           label: Strings.localHistory.savedVersions, empty: Strings.localHistory.empty, listWidth: 200)
		layOut(bottom: NSStackView(views: buttons), divider: 240)
		reload()
		show()
	}

	private func reload() {
		versions = document.versions
		table.reloadData()
		let empty = versions.isEmpty
		emptyLabel.isHidden = !empty
		split.isHidden = empty
		if !empty { table.selectRowIndexes([0], byExtendingSelection: false) }
		showSelected()
	}

	private var selected: LocalHistory.Version? {
		versions.indices.contains(table.selectedRow) ? versions[table.selectedRow] : nil
	}

	/// The name of the file, and how the selected version and the editor's text are called in a comparison.
	private func labels(of version: LocalHistory.Version) -> (name: String, old: String, new: String) {
		let name = document.url?.lastPathComponent ?? ""
		return (name, "\(name) (\(Self.relativeDateFormat.string(from: version.date)))", Strings.common.inEditor(name: name))
	}

	override func showSelected() {
		buttons.forEach { $0.isEnabled = selected != nil }
		guard let version = selected, let old = document.text(of: version) else { return clearDetail() }
		let labels = labels(of: version)
		detail.textStorage?.setAttributedString(CompareWindow.diff(
			old: old, new: document.text.rope.string, oldLabel: labels.old, newLabel: labels.new))
		detail.scrollToBeginningOfDocument(nil)
	}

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

	override var rowCount: Int { versions.count }

	@objc func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
		MinorMetrics.twoLineList.rowHeight + (versions[row].label == nil ? 0 : 16)
	}

	override func cell(row: Int) -> NSView? {
		let version = versions[row]
		return Self.cell(Self.relativeDateFormat.string(from: version.date),
		                 ByteCountFormatter.string(fromByteCount: Int64(version.size), countStyle: .file), heading: version.label)
	}
}
