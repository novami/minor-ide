import AppKit

/// Draws tables with their columns and lines from foreign keys to what they refer to.
/// Boxes can be dragged, the arrows go from table to table.
@MainActor
final class TableDiagramView: NSView {
	private struct Box {
		let structure: TableStructure
		/// Columns shown, the first of them under the heading.
		var rows: [SchemaColumn] = []
		var foreign: Set<String> = []
		var frame = NSRect.zero
	}

	private struct Link {
		let from: Int, to: Int
		let fromColumn: String?, toColumn: String?
	}

	private static let headerHeight: CGFloat = 26, rowHeight: CGFloat = 18, inset: CGFloat = 8, symbolWidth: CGFloat = 16
	private static let widths: ClosedRange<CGFloat> = 130...340
	private static let headerFont = NSFont.systemFont(ofSize: 12, weight: .semibold), rowFont = NSFont.systemFont(ofSize: 11)
	/// Columns are too small to read under this zoom.
	private static let readableZoom: CGFloat = 0.3

	private var boxes: [Box] = []
	private var links: [Link] = []
	private var structures: [TableStructure] = []
	private(set) var keysOnly = false
	private var selected: Int? {
		didSet { if selected != oldValue { needsDisplay = true } }
	}
	private var matches: Set<Int>?
	private var isExporting = false
	/// Where the mouse holds the dragged box, or the background when it holds none.
	private var dragOffset: NSPoint?
	private var dragStart = NSPoint.zero
	var onOpen: ((SchemaTable) -> Void)?

	override var isFlipped: Bool { true }
	override var acceptsFirstResponder: Bool { true }

	init() {
		super.init(frame: .zero)
		setAccessibilityElement(true)
		setAccessibilityRole(.group)
		setAccessibilityLabel(Strings.diagram.title)
		let menu = NSMenu()
		menu.delegate = self
		self.menu = menu
	}

	@available(*, unavailable) required init?(coder: NSCoder) { nil }

	// MARK: Content

	/// False when it shows the same already.
	@discardableResult
	func show(_ structures: [TableStructure], keysOnly: Bool) -> Bool {
		guard structures != self.structures || keysOnly != self.keysOnly else { return false }
		let name = selectedTable?.displayName
		(self.structures, self.keysOnly) = (structures, keysOnly)
		let places = Dictionary(structures.enumerated().map { ($1.table.displayName, $0) }, uniquingKeysWith: { first, _ in first })
		var referenced = Array(repeating: Set<String>(), count: structures.count)
		links = []
		for (at, one) in structures.enumerated() {
			for key in one.keys {
				guard let to = places[key.target] else { continue }
				let targets = key.targetColumns.isEmpty ? structures[to].columns.filter(\.primaryKey).map(\.name) : key.targetColumns
				referenced[to].formUnion(targets)
				links.append(Link(from: at, to: to, fromColumn: key.columns.first, toColumn: targets.first))
			}
		}
		boxes = structures.enumerated().map { at, one in
			var box = Box(structure: one, foreign: Set(one.keys.flatMap(\.columns)))
			box.rows = keysOnly ? one.columns.filter { $0.primaryKey || box.foreign.contains($0.name) || referenced[at].contains($0.name) } : one.columns
			box.frame.size = Self.size(box)
			return box
		}
		let origins = DiagramLayout.origins(boxes.map(\.frame.size), links: links.map { ($0.from, $0.to) })
		for at in boxes.indices { boxes[at].frame.origin = origins[at] }
		selected = name.flatMap { places[$0] }
		matches = nil
		fitSize()
		needsDisplay = true
		return true
	}

	private static func size(_ box: Box) -> NSSize {
		func width(_ text: String, _ font: NSFont) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
		// Only the longest texts are measured, one of them is the widest.
		let longest = box.rows.sorted { $0.name.count + $0.type.count > $1.name.count + $1.type.count }.prefix(4)
		let rows = longest.map { width($0.name + "   " + $0.type, rowFont) + symbolWidth }.max() ?? 0
		let wanted = max(rows, width(box.structure.table.displayName, headerFont)) + inset * 2 + 4
		return NSSize(width: min(max(wanted.rounded(.up), widths.lowerBound), widths.upperBound),
		              height: headerHeight + CGFloat(box.rows.count) * rowHeight + (box.rows.isEmpty ? 0 : 6))
	}

	/// What the tables take, with a margin.
	var contentSize: NSSize {
		NSSize(width: (boxes.map(\.frame.maxX).max() ?? 0) + DiagramLayout.margin, height: (boxes.map(\.frame.maxY).max() ?? 0) + DiagramLayout.margin)
	}

	private func fitSize() { setFrameSize(contentSize) }

	var selectedTable: SchemaTable? { selected.map { boxes[$0].structure.table } }

	/// Dims tables whose names do not contain `text` and selects the next one that does.
	func find(_ text: String, next: Bool = false) {
		let found = text.isEmpty ? [] : boxes.indices.filter { boxes[$0].structure.table.displayName.localizedCaseInsensitiveContains(text) }
		matches = text.isEmpty ? nil : Set(found)
		needsDisplay = true
		guard let first = found.first else { return }
		if let selected, found.contains(selected), !next { return }
		select(next ? found.first { $0 > selected ?? -1 } ?? first : first)
	}

	private func select(_ index: Int) {
		selected = index
		scrollToVisible(boxes[index].frame.insetBy(dx: -20, dy: -20))
		NSAccessibility.post(element: self, notification: .selectedChildrenChanged)
	}

	/// The diagram for paper, always in light colors.
	func pdf() -> Data {
		let old = (appearance, selected, matches)
		appearance = NSAppearance(named: .aqua)
		(selected, matches, isExporting) = (nil, nil, true)
		defer {
			(appearance, selected, matches) = old
			isExporting = false
		}
		return dataWithPDF(inside: bounds)
	}

	// MARK: Drawing

	override func draw(_ dirtyRect: NSRect) {
		(isExporting ? .white : NSColor.underPageBackgroundColor).setFill()
		dirtyRect.fill()
		let readable = isExporting || (enclosingScrollView?.magnification ?? 1) >= Self.readableZoom
		for link in links where !isLit(link) { draw(link, in: dirtyRect) }
		for link in links where isLit(link) { draw(link, in: dirtyRect) }
		for at in boxes.indices where boxes[at].frame.insetBy(dx: -3, dy: -3).intersects(dirtyRect) { draw(at, readable: readable) }
	}

	private func isLit(_ link: Link) -> Bool { selected.map { link.from == $0 || link.to == $0 } ?? false }

	private func isDimmed(_ at: Int) -> Bool { matches.map { !$0.contains(at) } ?? false }

	/// The height of a column in its box, of the heading when it is not shown.
	private func height(of column: String?, in box: Box) -> CGFloat {
		guard let row = box.rows.firstIndex(where: { $0.name == column }) else { return box.frame.minY + Self.headerHeight / 2 }
		return box.frame.minY + Self.headerHeight + 3 + (CGFloat(row) + 0.5) * Self.rowHeight
	}

	private func draw(_ link: Link, in dirtyRect: NSRect) {
		let from = boxes[link.from], to = boxes[link.to]
		// The sides that face each other, both right ones for boxes above each other.
		let leaves: CGFloat = from.frame.minX > to.frame.maxX ? -1 : 1, enters: CGFloat = from.frame.maxX < to.frame.minX ? -1 : 1
		let start = NSPoint(x: leaves < 0 ? from.frame.minX : from.frame.maxX, y: height(of: link.fromColumn, in: from))
		let end = NSPoint(x: enters < 0 ? to.frame.minX : to.frame.maxX, y: height(of: link.toColumn, in: to))
		let bend = min(max(abs(start.x - end.x) / 2, 30), 120)
		let area = NSRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(start.x - end.x), height: abs(start.y - end.y))
		guard area.insetBy(dx: -bend - 4, dy: -8).intersects(dirtyRect) else { return }
		let lit = isLit(link)
		let color = lit ? NSColor.controlAccentColor : NSColor.secondaryLabelColor.withAlphaComponent(isDimmed(link.from) || isDimmed(link.to) ? 0.15 : 0.55)
		color.set()
		let tip = NSPoint(x: end.x + enters * 7, y: end.y)
		let path = NSBezierPath()
		path.lineWidth = lit ? 2 : 1
		path.move(to: start)
		path.curve(to: tip, controlPoint1: NSPoint(x: start.x + leaves * bend, y: start.y), controlPoint2: NSPoint(x: tip.x + enters * bend, y: tip.y))
		path.stroke()
		let arrow = NSBezierPath()
		arrow.move(to: end)
		arrow.line(to: NSPoint(x: tip.x + enters, y: tip.y - 4))
		arrow.line(to: NSPoint(x: tip.x + enters, y: tip.y + 4))
		arrow.close()
		arrow.fill()
	}

	private func draw(_ at: Int, readable: Bool) {
		let box = boxes[at], frame = box.frame, isSelected = at == selected
		NSGraphicsContext.saveGraphicsState()
		defer { NSGraphicsContext.restoreGraphicsState() }
		if isDimmed(at) { NSGraphicsContext.current?.cgContext.setAlpha(0.3) }
		let outline = NSBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
		NSColor.textBackgroundColor.setFill()
		outline.fill()
		let header = NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: Self.headerHeight)
		NSGraphicsContext.saveGraphicsState()
		outline.addClip()
		(isSelected ? NSColor.controlAccentColor : NSColor.systemBlue.withAlphaComponent(0.18)).setFill()
		header.fill()
		NSGraphicsContext.restoreGraphicsState()
		(isSelected ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
		outline.lineWidth = isSelected ? 2 : 1
		outline.stroke()
		Self.draw(box.structure.table.displayName, Self.headerFont, isSelected ? .alternateSelectedControlTextColor : .labelColor,
		          in: header.insetBy(dx: Self.inset, dy: 5))
		guard readable else { return }
		var y = header.maxY + 3
		for column in box.rows {
			let line = NSRect(x: frame.minX + Self.inset, y: y, width: frame.width - Self.inset * 2, height: Self.rowHeight)
			y += Self.rowHeight
			let symbol: (String, NSColor)? = column.primaryKey ? ("key", .systemOrange) : box.foreign.contains(column.name) ? ("link", .systemPurple) : nil
			if let symbol { draw(symbol: symbol.0, symbol.1, at: NSPoint(x: line.minX + 5, y: line.midY)) }
			let text = NSRect(x: line.minX + Self.symbolWidth, y: line.minY + 2, width: line.width - Self.symbolWidth, height: line.height - 2)
			let name = (column.name as NSString).size(withAttributes: [.font: Self.rowFont]).width.rounded(.up) + 1
			Self.draw(column.name, Self.rowFont, .labelColor, in: NSRect(x: text.minX, y: text.minY, width: min(name, text.width), height: text.height))
			let rest = text.width - name - 8
			if rest > 16 {
				Self.draw(column.type, Self.rowFont, .secondaryLabelColor, in: NSRect(x: text.maxX - rest, y: text.minY, width: rest, height: text.height), alignment: .right)
			}
		}
	}

	private static func draw(_ text: String, _ font: NSFont, _ color: NSColor, in rect: NSRect, alignment: NSTextAlignment = .left) {
		let style = NSMutableParagraphStyle()
		style.lineBreakMode = .byTruncatingTail
		style.alignment = alignment
		(text as NSString).draw(in: rect, withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
	}

	private func draw(symbol: String, _ color: NSColor, at center: NSPoint) {
		let look = NSImage.SymbolConfiguration(pointSize: 9, weight: .regular).applying(.init(paletteColors: [color]))
		guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(look) else { return }
		let place = NSRect(x: center.x - image.size.width / 2, y: center.y - image.size.height / 2, width: image.size.width, height: image.size.height)
		// A PDF would fill the whole rectangle of a symbol, so it gets a fine picture of it.
		let picture = isExporting ? image.cgImage(forProposedRect: nil, context: nil, hints: [.ctm: AffineTransform(scale: 6) as NSAffineTransform]).map { NSImage(cgImage: $0, size: place.size) } : nil
		(picture ?? image).draw(in: place, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
	}

	// MARK: Mouse and keys

	private func box(at point: NSPoint) -> Int? { boxes.indices.last { boxes[$0].frame.contains(point) } }

	override func mouseDown(with event: NSEvent) {
		window?.makeFirstResponder(self)
		let point = convert(event.locationInWindow, from: nil)
		selected = box(at: point)
		dragStart = point
		dragOffset = selected.map { NSPoint(x: point.x - boxes[$0].frame.minX, y: point.y - boxes[$0].frame.minY) }
		if event.clickCount == 2 { showData(nil) }
	}

	override func mouseDragged(with event: NSEvent) {
		let point = convert(event.locationInWindow, from: nil)
		guard let selected, let dragOffset else {
			// The background is pulled like a sheet of paper.
			let visible = visibleRect.origin
			scroll(NSPoint(x: visible.x + dragStart.x - point.x, y: visible.y + dragStart.y - point.y))
			return
		}
		boxes[selected].frame.origin = NSPoint(x: max(point.x - dragOffset.x, 4), y: max(point.y - dragOffset.y, 4))
		needsDisplay = true
		autoscroll(with: event)
	}

	override func mouseUp(with event: NSEvent) {
		if dragOffset != nil { fitSize() }
		dragOffset = nil
	}

	override func keyDown(with event: NSEvent) {
		switch event.specialKey {
		case .leftArrow: move(-1, 0)
		case .rightArrow: move(1, 0)
		case .upArrow: move(0, -1)
		case .downArrow: move(0, 1)
		case .carriageReturn, .enter: showData(nil)
		default:
			if event.keyCode == 53 { selected = nil } else { super.keyDown(with: event) }
		}
	}

	/// Selects the nearest table in a direction, the first one when none is selected.
	func move(_ dx: CGFloat, _ dy: CGFloat) {
		guard let selected else { return boxes.isEmpty ? () : select(0) }
		let from = boxes[selected].frame
		func distance(_ to: NSRect) -> CGFloat? {
			let along = (to.midX - from.midX) * dx + (to.midY - from.midY) * dy, aside = abs((to.midX - from.midX) * dy) + abs((to.midY - from.midY) * dx)
			return along > 1 ? along + aside * 2 : nil
		}
		let near = boxes.indices.compactMap { at in at == selected ? nil : distance(boxes[at].frame).map { (at, $0) } }
		if let next = near.min(by: { $0.1 < $1.1 }) { select(next.0) }
	}

	override func menu(for event: NSEvent) -> NSMenu? {
		guard let at = box(at: convert(event.locationInWindow, from: nil)) else { return nil }
		selected = at
		return super.menu(for: event)
	}

	@objc private func showData(_ sender: Any?) {
		if let selectedTable { onOpen?(selectedTable) }
	}

	@objc private func copyName(_ sender: Any?) {
		guard let selectedTable else { return }
		NSPasteboard.general.clearContents()
		NSPasteboard.general.setString(selectedTable.displayName, forType: .string)
	}

	// MARK: Accessibility

	override func accessibilityChildren() -> [Any]? {
		boxes.indices.map(element)
	}

	override func accessibilitySelectedChildren() -> [Any]? { selected.map { [element($0)] } ?? [] }

	private func element(_ at: Int) -> Any {
		let box = boxes[at], frame = window?.convertToScreen(convert(box.frame, to: nil)) ?? .zero
		let label = ([box.structure.table.displayName] + box.rows.map(\.name)).joined(separator: ", ")
		return NSAccessibilityElement.element(withRole: .button, frame: frame, label: label, parent: self)
	}
}

extension TableDiagramView: NSMenuDelegate {
	func menuNeedsUpdate(_ menu: NSMenu) {
		menu.removeAllItems()
		menu.addItem(withTitle: Strings.database.showData, action: #selector(showData(_:)), keyEquivalent: "").target = self
		menu.addItem(withTitle: Strings.database.copyName, action: #selector(copyName(_:)), keyEquivalent: "").target = self
		MenuIcons.apply(to: menu)
	}
}
