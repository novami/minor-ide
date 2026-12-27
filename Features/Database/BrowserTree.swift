import AppKit
import MinorUI

/// What the trees of the right panel (a database, files of a server) have in common: rows of a
/// symbol and a name that is never wrapped or cut, the tree scrolls sideways instead.
@MainActor
enum BrowserTree {
	private static let spacing: CGFloat = 6

	/// Makes `outline` such a tree in `scroll`, `message` above it is a small grey text.
	static func prepare(_ outline: ResultsOutline, in scroll: NSScrollView, message: NSTextField, label: String) {
		message.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		message.textColor = .secondaryLabelColor
		message.isSelectable = true
		let column = NSTableColumn(identifier: .init("tree"))
		outline.addTableColumn(column)
		outline.outlineTableColumn = column
		outline.headerView = nil
		outline.style = .plain
		MinorMetrics.list.apply(to: outline)
		outline.rowHeight = TreeRow.height
		outline.columnAutoresizingStyle = .noColumnAutoresizing
		outline.setAccessibilityLabel(label)
		scroll.documentView = outline
		scroll.hasVerticalScroller = true
		scroll.hasHorizontalScroller = true
		scroll.autohidesScrollers = true
		scroll.drawsBackground = false
	}

	static func cell(_ text: NSAttributedString, symbol: String, tint: NSColor?, symbolSize: CGFloat = TreeRow.symbolSize,
	                 toolTip: String) -> NSTableCellView {
		let image = NSImageView(image: NSImage.symbol(symbol, nil))
		image.symbolConfiguration = .init(pointSize: symbolSize, weight: .regular)
		image.contentTintColor = tint
		image.widthAnchor.constraint(equalToConstant: TreeRow.iconSize).isActive = true
		image.heightAnchor.constraint(equalToConstant: TreeRow.iconSize).isActive = true
		let label = NSTextField(labelWithAttributedString: text)
		label.lineBreakMode = .byClipping
		label.usesSingleLineMode = true
		label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		let stack = NSStackView(views: [image, label])
		stack.spacing = spacing
		stack.translatesAutoresizingMaskIntoConstraints = false
		let cell = NSTableCellView()
		cell.textField = label
		cell.addSubview(stack)
		NSLayoutConstraint.activate([
			stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
			stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
		])
		cell.toolTip = toolTip
		return cell
	}

	/// Makes the column as wide as the longest visible row, or as the panel when that is wider.
	static func fitWidth(of outline: NSOutlineView, in scroll: NSScrollView, text: (Any) -> NSAttributedString?) {
		var widest: CGFloat = 0
		for row in 0..<outline.numberOfRows {
			guard let item = outline.item(atRow: row), let text = text(item) else { continue }
			let indent = CGFloat(outline.level(forRow: row) + 1) * outline.indentationPerLevel
			widest = max(widest, indent + TreeRow.iconSize + spacing + ceil(text.size().width) + 24)
		}
		let column = outline.tableColumns[0]
		let width = max(widest, scroll.steadyWidth)
		guard column.width != width else { return }
		column.minWidth = width
		column.width = width
	}
}
