import AppKit

/// A text column that paints a band behind every changed row.
private final class BandTextView: NSTextView {
	var bands: [NSColor?] = []
	var lineHeight: CGFloat = 16

	override func drawBackground(in rect: NSRect) {
		super.drawBackground(in: rect)
		let inset = textContainerInset.height
		let first = max(0, Int((rect.minY - inset) / lineHeight))
		let last = min(bands.count - 1, Int((rect.maxY - inset) / lineHeight))
		guard first <= last else { return }
		for row in first...last {
			guard let color = bands[row] else { continue }
			color.setFill()
			NSRect(x: rect.minX, y: inset + CGFloat(row) * lineHeight, width: rect.width, height: lineHeight).fill()
		}
	}
}

/// The strip between the columns with one arrow per change.
private final class ChangeGutter: NSView {
	var arrows: [(block: Int, y: CGFloat)] = []
	var scrollY: CGFloat = 0 { didSet { needsDisplay = true } }
	var lineHeight: CGFloat = 16
	var onClick: ((Int) -> Void)?
	override var isFlipped: Bool { true }

	private func rect(_ y: CGFloat) -> NSRect { NSRect(x: 4, y: y - scrollY, width: 20, height: lineHeight) }

	override func draw(_ dirtyRect: NSRect) {
		let config = NSImage.SymbolConfiguration(paletteColors: [.secondaryLabelColor])
		guard let image = NSImage(systemSymbolName: "arrow.right", accessibilityDescription: Strings.compare.revertChange)?.withSymbolConfiguration(config) else { return }
		for arrow in arrows where rect(arrow.y).intersects(dirtyRect) { image.draw(in: rect(arrow.y).insetBy(dx: 3, dy: 1)) }
	}

	override func mouseDown(with event: NSEvent) {
		let point = convert(event.locationInWindow, from: nil)
		if let hit = arrows.first(where: { rect($0.y).contains(point) }) { onClick?(hit.block) }
	}
}

/// Two synchronously scrolling columns, the old text left and the new text right, with the
/// changed rows banded, the changed words marked and an arrow per change that puts the old
/// lines back into the new text (only when `canRevert`).
@MainActor
final class SideBySideView: NSView {
	var canRevert = false
	var onRevert: ((Int) -> Void)?

	private static let lineHeight: CGFloat = 16
	private static let inset: CGFloat = 4
	private let left = NSScrollView(), right = NSScrollView()
	private let leftText: BandTextView, rightText: BandTextView
	private let gutter = ChangeGutter()
	private let leftLabel: NSTextField, rightLabel: NSTextField
	private var syncing = false
	private(set) var oldLines: [String] = [], newLines: [String] = []
	private(set) var blocks: [SideBySide.Block] = []
	private var blockRows: [Int] = []

	init(oldLabel: String, newLabel: String) {
		leftText = Self.makeColumn(left)
		rightText = Self.makeColumn(right)
		leftLabel = NSTextField(labelWithString: oldLabel)
		rightLabel = NSTextField(labelWithString: newLabel)
		super.init(frame: .zero)
		left.verticalScrollElasticity = .none
		left.hasVerticalScroller = false
		gutter.lineHeight = Self.lineHeight
		gutter.toolTip = Strings.compare.revertChange
		gutter.onClick = { [weak self] in self?.onRevert?($0) }
		for label in [leftLabel, rightLabel] {
			label.font = .systemFont(ofSize: 11)
			label.textColor = .secondaryLabelColor
			label.lineBreakMode = .byTruncatingMiddle
		}
		for sub in [leftLabel, rightLabel, left, gutter, right] {
			sub.translatesAutoresizingMaskIntoConstraints = false
			addSubview(sub)
		}
		NSLayoutConstraint.activate([
			leftLabel.topAnchor.constraint(equalTo: topAnchor, constant: 4),
			leftLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
			leftLabel.trailingAnchor.constraint(equalTo: left.trailingAnchor, constant: -8),
			rightLabel.topAnchor.constraint(equalTo: leftLabel.topAnchor),
			rightLabel.leadingAnchor.constraint(equalTo: right.leadingAnchor, constant: 8),
			rightLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
			left.topAnchor.constraint(equalTo: leftLabel.bottomAnchor, constant: 4),
			left.bottomAnchor.constraint(equalTo: bottomAnchor),
			left.leadingAnchor.constraint(equalTo: leadingAnchor),
			gutter.topAnchor.constraint(equalTo: left.topAnchor),
			gutter.bottomAnchor.constraint(equalTo: bottomAnchor),
			gutter.leadingAnchor.constraint(equalTo: left.trailingAnchor),
			gutter.widthAnchor.constraint(equalToConstant: 28),
			right.topAnchor.constraint(equalTo: left.topAnchor),
			right.bottomAnchor.constraint(equalTo: bottomAnchor),
			right.leadingAnchor.constraint(equalTo: gutter.trailingAnchor),
			right.trailingAnchor.constraint(equalTo: trailingAnchor),
			left.widthAnchor.constraint(equalTo: right.widthAnchor)
		])
		for scroll in [left, right] {
			scroll.contentView.postsBoundsChangedNotifications = true
			NotificationCenter.default.addObserver(self, selector: #selector(scrolled(_:)),
			                                       name: NSView.boundsDidChangeNotification, object: scroll.contentView)
		}
		leftText.setAccessibilityLabel(oldLabel)
		rightText.setAccessibilityLabel(newLabel)
	}

	required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

	deinit { NotificationCenter.default.removeObserver(self) }

	private static func makeColumn(_ scroll: NSScrollView) -> BandTextView {
		let view = BandTextView(frame: .zero)
		view.isEditable = false
		view.isSelectable = true
		view.lineHeight = lineHeight
		view.textContainerInset = NSSize(width: 4, height: inset)
		view.isHorizontallyResizable = true
		view.isVerticallyResizable = true
		view.autoresizingMask = [.width]
		view.minSize = .zero
		view.maxSize = NSSize(width: 1e7, height: 1e7)
		view.textContainer?.widthTracksTextView = false
		view.textContainer?.containerSize = NSSize(width: 1e7, height: 1e7)
		view.backgroundColor = .textBackgroundColor
		scroll.documentView = view
		scroll.hasVerticalScroller = true
		scroll.hasHorizontalScroller = true
		scroll.autohidesScrollers = true
		scroll.drawsBackground = true
		scroll.backgroundColor = .textBackgroundColor
		return view
	}

	@objc private func scrolled(_ note: Notification) {
		guard !syncing, let clip = note.object as? NSClipView else { return }
		syncing = true
		defer { syncing = false }
		let other = clip === left.contentView ? right : left
		other.contentView.scroll(to: clip.bounds.origin)
		other.reflectScrolledClipView(other.contentView)
		gutter.scrollY = right.contentView.bounds.minY
	}

	func show(old: String, new: String) {
		oldLines = old.components(separatedBy: "\n")
		newLines = new.components(separatedBy: "\n")
		let layout = SideBySide.layout(oldLines, newLines)
		blocks = layout.blocks
		blockRows = [Int](repeating: 0, count: blocks.count)
		for (index, row) in layout.rows.enumerated().reversed() { if let block = row.block { blockRows[block] = index } }

		let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
		let style = NSMutableParagraphStyle()
		style.minimumLineHeight = Self.lineHeight
		style.maximumLineHeight = Self.lineHeight
		let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: style]
		let gap = NSColor.secondaryLabelColor.withAlphaComponent(0.08)
		let removed = NSColor.systemRed.withAlphaComponent(0.18), added = NSColor.systemGreen.withAlphaComponent(0.18)
		let removedWord = NSColor.systemRed.withAlphaComponent(0.4), addedWord = NSColor.systemGreen.withAlphaComponent(0.4)
		let leftString = NSMutableAttributedString(), rightString = NSMutableAttributedString()
		var leftBands: [NSColor?] = [], rightBands: [NSColor?] = []
		for (index, row) in layout.rows.enumerated() {
			let a = row.old.map { oldLines[$0] }, b = row.new.map { newLines[$0] }
			let end = index == layout.rows.count - 1 ? "" : "\n"
			let leftStart = leftString.length, rightStart = rightString.length
			leftString.append(NSAttributedString(string: (a ?? "") + end, attributes: base))
			rightString.append(NSAttributedString(string: (b ?? "") + end, attributes: base))
			if row.block == nil {
				leftBands.append(nil); rightBands.append(nil)
				continue
			}
			leftBands.append(a == nil ? gap : removed)
			rightBands.append(b == nil ? gap : added)
			if let a, let b, a.utf16.count < 2000, b.utf16.count < 2000 {
				let words = SideBySide.changedRanges(a, b)
				for r in words.old { leftString.addAttribute(.backgroundColor, value: removedWord, range: NSRange(location: leftStart + r.lowerBound, length: r.count)) }
				for r in words.new { rightString.addAttribute(.backgroundColor, value: addedWord, range: NSRange(location: rightStart + r.lowerBound, length: r.count)) }
			}
		}
		leftText.textStorage?.setAttributedString(leftString)
		rightText.textStorage?.setAttributedString(rightString)
		leftText.bands = leftBands
		rightText.bands = rightBands
		leftText.needsDisplay = true
		rightText.needsDisplay = true
		gutter.isHidden = !canRevert
		gutter.arrows = canRevert ? blocks.indices.map { ($0, Self.inset + CGFloat(blockRows[$0]) * Self.lineHeight) } : []
		gutter.needsDisplay = true
	}

	var scrollOrigin: NSPoint {
		get { right.contentView.bounds.origin }
		set {
			right.contentView.scroll(to: newValue)
			right.reflectScrolledClipView(right.contentView)
		}
	}

	/// Scrolls to the next or previous change, wrapping around at the ends.
	func goToChange(forward: Bool) {
		guard !blocks.isEmpty else { return }
		let margin: CGFloat = 3
		let top = right.contentView.bounds.minY + margin * Self.lineHeight
		func y(_ block: Int) -> CGFloat { Self.inset + CGFloat(blockRows[block]) * Self.lineHeight }
		let target: Int
		if forward {
			target = blocks.indices.first { y($0) > top + 1 } ?? 0
		} else {
			target = blocks.indices.last { y($0) < top - 1 } ?? blocks.count - 1
		}
		scrollOrigin = NSPoint(x: right.contentView.bounds.minX, y: max(0, y(target) - margin * Self.lineHeight))
	}
}
