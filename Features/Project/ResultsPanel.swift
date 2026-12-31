import AppKit
import MinorUI

/// A row of a `ResultsPanel` with the rows below it.
@MainActor
protocol ResultRow: AnyObject {
	var childCount: Int { get }
	func child(_ index: Int) -> any ResultRow
}

extension ResultRow {
	var childCount: Int { 0 }
	func child(_ index: Int) -> any ResultRow { self }
}

/// A section of the bottom panel with a status line and a tree of places. A click shows the place
/// in the editor, Return or a double click also moves the focus there.
///
/// Subclasses override the methods under "For subclasses". They cannot add optional methods of the
/// outline's delegate without `@objc`, AppKit would not find them.
@MainActor
class ResultsPanel: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
	let view = PanelContentView()
	let status = NSTextField(labelWithString: "")
	let outline = ResultsOutline()

	/// `label` names the list for VoiceOver. A subclass with more than the list lays itself out.
	init(label: String, laysOut: Bool = true) {
		super.init()
		outline.dataSource = self
		outline.delegate = self
		outline.target = self
		outline.action = #selector(rowClicked(_:))
		outline.doubleAction = #selector(rowOpened(_:))
		outline.onReturn = { [weak self] in self?.openSelected(focusEditor: true, record: true) }
		outline.setAccessibilityLabel(label)
		if laysOut { outline.embed(in: view, below: status) }
	}

	/// Puts the keyboard focus on the list.
	func focus() { view.window?.makeFirstResponder(outline) }

	/// Shows changed rows, all of them expanded.
	func reloadRows() {
		outline.reloadData()
		outline.expandItem(nil, expandChildren: true)
	}

	// MARK: For subclasses

	/// The rows at the top.
	var rowCount: Int { 0 }

	func row(_ index: Int) -> any ResultRow { fatalError("not overridden") }

	func cell(for row: any ResultRow) -> NSView? { nil }

	/// Whether the arrow keys show the places passed.
	var followsArrows: Bool { true }

	/// Shows the place of the selected row. `record` false leaves it out of the jumps Back returns to.
	func openSelected(focusEditor: Bool, record: Bool) {}

	// MARK: Opening

	/// Opens a file of a result. nil when it did not open.
	func open(_ url: URL, from project: Project?, record: Bool) -> (document: FileDocument, editor: EditorView)? {
		guard let app = NSApp.delegate as? AppDelegate else { return nil }
		if record { recordJump() }
		app.open(url, from: project)
		guard let doc = FileDocument.document(for: url), let editor = doc.text.frontView else { return nil }
		return (doc, editor)
	}

	func recordJump() { (view.window?.delegate as? DocumentWindow)?.recordJump() }

	/// Shows a place of an opened file and puts the focus there or back into the list.
	func reveal(_ range: Range<Int>, in editor: EditorView, focusEditor: Bool) {
		editor.reveal(range)
		if focusEditor {
			editor.window?.makeFirstResponder(editor)
		} else {
			// The panel moves with the tab in front. Keep browsing results there.
			DispatchQueue.main.async { [weak self] in self?.focus() }
		}
	}

	@objc private func rowClicked(_ sender: Any?) {
		guard outline.clickedRow >= 0 else { return }
		openSelected(focusEditor: false, record: true)
	}

	@objc private func rowOpened(_ sender: Any?) { openSelected(focusEditor: true, record: true) }

	func outlineViewSelectionDidChange(_ notification: Notification) {
		// Browsing with the arrow keys is not a jump of its own (Back returns to where it began).
		if followsArrows, NSApp.currentEvent?.type == .keyDown { openSelected(focusEditor: false, record: false) }
	}

	// MARK: Outline

	func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
		item == nil ? rowCount : (item as? any ResultRow)?.childCount ?? 0
	}

	func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
		(item as? any ResultRow)?.child(index) ?? row(index)
	}

	func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
		((item as? any ResultRow)?.childCount ?? 0) > 0
	}

	func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
		(item as? any ResultRow).flatMap(cell(for:))
	}

	// MARK: Cells

	/// A cell of the kind `id`, used again when one scrolled away.
	func cell(_ id: String, icon: Bool) -> NSTableCellView {
		let id = NSUserInterfaceItemIdentifier(id)
		return outline.makeView(withIdentifier: id, owner: self) as? NSTableCellView ?? Self.cell(id, icon: icon)
	}

	/// The row of a file: its name, folder and what is in it.
	func fileCell(path: String, count: String) -> NSTableCellView {
		let cell = cell("FileRow", icon: true)
		let name = (path as NSString).lastPathComponent, folder = (path as NSString).deletingLastPathComponent
		if let image = cell.imageView { FileIcon.show(name, in: image) }
		cell.textField?.attributedStringValue = Self.text(name, bold: true, detail: (folder.isEmpty ? "" : "  " + folder) + "  ·  " + count)
		cell.toolTip = nil
		cell.setAccessibilityLabel(path)
		return cell
	}

	/// Shows the icon of a severity, returns its name for VoiceOver.
	static func showIcon(of severity: EditorDiagnostic.Severity, in cell: NSTableCellView) -> String {
		cell.imageView?.image = HoverController.severityIcon(severity, size: 14)
		return HoverController.severitySymbol(severity).1
	}

	/// A title followed by a grey detail.
	static func text(_ title: String, bold: Bool = false, detail: String) -> NSAttributedString {
		let text = NSMutableAttributedString(string: title, attributes: [.font: bold ? MinorMetrics.list.boldFont : MinorMetrics.list.font])
		text.append(NSAttributedString(string: detail, attributes: [
			.font: MinorMetrics.list.font, .foregroundColor: NSColor.secondaryLabelColor,
		]))
		// The text brings its own way of breaking lines, the one of the field does not count.
		let style = NSMutableParagraphStyle()
		style.lineBreakMode = .byTruncatingTail
		text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
		return text
	}

	static func cell(_ id: NSUserInterfaceItemIdentifier, icon: Bool) -> NSTableCellView {
		let cell = NSTableCellView()
		cell.identifier = id
		let text = NSTextField(labelWithString: "")
		text.font = MinorMetrics.list.font
		text.lineBreakMode = .byTruncatingTail
		text.translatesAutoresizingMaskIntoConstraints = false
		cell.addSubview(text)
		cell.textField = text
		var leading = cell.leadingAnchor
		if icon {
			let image = NSImageView()
			image.translatesAutoresizingMaskIntoConstraints = false
			cell.addSubview(image)
			cell.imageView = image
			NSLayoutConstraint.activate([
				image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
				image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
				image.widthAnchor.constraint(equalToConstant: MinorMetrics.iconSize),
				image.heightAnchor.constraint(equalToConstant: MinorMetrics.iconSize),
			])
			leading = image.trailingAnchor
		}
		NSLayoutConstraint.activate([
			text.leadingAnchor.constraint(equalTo: leading, constant: 4),
			text.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
			text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
		])
		return cell
	}

#if DEBUG
	// Snapshot mode.
	var statusText: String { status.stringValue }
#endif
}

/// Return opens the selected result, Delete drops it.
final class ResultsOutline: NSOutlineView {
	var onReturn: (() -> Void)?
	var onDelete: (() -> Void)?

	override func keyDown(with event: NSEvent) {
		switch event.keyCode {
		case 36, 76: onReturn?()
		case 51, 117: onDelete?()
		default: super.keyDown(with: event)
		}
	}

	/// Makes the tree a list of one column in a scroll view of its own, with `status` as a small
	/// line that gives way to the width.
	func prepare(status: NSTextField) -> NSScrollView {
		status.textColor = .secondaryLabelColor
		status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		status.lineBreakMode = .byTruncatingTail
		status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		let column = NSTableColumn(identifier: .init("result"))
		addTableColumn(column)
		outlineTableColumn = column
		headerView = nil
		style = .plain
		MinorMetrics.list.apply(to: self)
		let scroll = NSScrollView()
		scroll.documentView = self
		scroll.hasVerticalScroller = true
		scroll.autohidesScrollers = true
		scroll.drawsBackground = false
		return scroll
	}

	/// Lays the tree out in `view` as a scrolling list under a status line.
	func embed(in view: NSView, below status: NSTextField) {
		let scroll = prepare(status: status)
		for v in [status, scroll] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			view.addSubview(v)
		}
		NSLayoutConstraint.activate([
			status.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
			status.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
			status.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -8),
			scroll.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 6),
			scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
			scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
			scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
		])
	}
}
