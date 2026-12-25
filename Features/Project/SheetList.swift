import AppKit
import MinorUI

/// The list at the left of a sheet that edits several named items, with the buttons for adding and
/// removing under it.
@MainActor
final class SheetList: NSObject, NSTableViewDataSource, NSTableViewDelegate {
	let view = NSStackView()
	let removeButton = NSButton()
	/// The names shown, an empty one as untitled.
	var names: () -> [String] = { [] }
	/// A symbol at the end of the row and what it says.
	var badge: (Int) -> (symbol: String, label: String)? = { _ in nil }
	var onSelect: ((Int) -> Void)?
	var onAdd: (() -> Void)?
	var onRemove: (() -> Void)?
	private let table = NSTableView()
	private var selected: Int?

	init(label: String) {
		super.init()
		table.addTableColumn(NSTableColumn(identifier: .init("name")))
		table.headerView = nil
		MinorMetrics.list.apply(to: table)
		table.dataSource = self
		table.delegate = self
		table.setAccessibilityLabel(label)
		let scroll = NSScrollView()
		scroll.documentView = table
		scroll.hasVerticalScroller = true
		scroll.borderType = .lineBorder
		let addButton = NSButton()
		for (button, symbol, title, action) in [
			(addButton, "plus", Strings.common.add, #selector(addPressed(_:))),
			(removeButton, "minus", Strings.savedList.delete, #selector(removePressed(_:))),
		] {
			button.image = NSImage.symbol(symbol, title)
			button.toolTip = title
			button.bezelStyle = .smallSquare
			button.target = self
			button.action = action
			button.widthAnchor.constraint(equalToConstant: 26).isActive = true
			button.heightAnchor.constraint(equalToConstant: 22).isActive = true
		}
		let bar = NSStackView(views: [addButton, removeButton])
		bar.spacing = 4
		view.setViews([scroll, bar], in: .leading)
		view.orientation = .vertical
		view.alignment = .leading
		view.spacing = 6
		scroll.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true
	}

	/// After the items or the selection changed.
	func reload(selecting index: Int?) {
		selected = index
		table.reloadData()
		if let index { table.selectRowIndexes([index], byExtendingSelection: false) }
	}

	func reloadName(at row: Int) { table.reloadData(forRowIndexes: [row], columnIndexes: [0]) }

	@objc private func addPressed(_ sender: Any?) { onAdd?() }
	@objc private func removePressed(_ sender: Any?) { onRemove?() }

	func numberOfRows(in tableView: NSTableView) -> Int { names().count }

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		let name = names()[row]
		let field = NSTextField(labelWithString: name.isEmpty ? Strings.runConfiguration.untitled : name)
		field.font = MinorMetrics.list.font
		field.lineBreakMode = .byTruncatingTail
		field.translatesAutoresizingMaskIntoConstraints = false
		let cell = NSTableCellView()
		cell.addSubview(field)
		cell.textField = field
		NSLayoutConstraint.activate([
			field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
			field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
		])
		guard let badge = badge(row) else {
			field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2).isActive = true
			return cell
		}
		let image = NSImageView(image: NSImage.symbol(badge.symbol, badge.label))
		image.contentTintColor = .secondaryLabelColor
		image.symbolConfiguration = .init(pointSize: 10, weight: .regular)
		image.toolTip = badge.label
		image.setContentCompressionResistancePriority(.required, for: .horizontal)
		image.translatesAutoresizingMaskIntoConstraints = false
		cell.addSubview(image)
		field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		NSLayoutConstraint.activate([
			field.trailingAnchor.constraint(lessThanOrEqualTo: image.leadingAnchor, constant: -4),
			image.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
			image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
		])
		return cell
	}

	func tableViewSelectionDidChange(_ notification: Notification) {
		let row = table.selectedRow
		guard row != selected else { return }
		// A click under the rows keeps the shown one.
		guard table.numberOfRows > row, row >= 0 else {
			if let selected { table.selectRowIndexes([selected], byExtendingSelection: false) }
			return
		}
		onSelect?(row)
	}
}
