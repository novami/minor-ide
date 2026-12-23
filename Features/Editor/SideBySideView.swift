import AppKit

/// A text column that paints a band behind every changed row.
final class BandTextView: NSTextView {
	/// Marks the line break of a row that only fills the place of a missing line.
	static let gap = NSAttributedString.Key("MinorIDEGap")

	var bands: [NSColor?] = []
	var lineHeight: CGFloat = 16
	/// Undo of the comparison. The gaps make the steps of the text view useless, and it would add
	/// them to any manager it finds.
	var comparisonUndo: (() -> UndoManager)?
	override var undoManager: UndoManager? { nil }

	/// Never narrower than this. The scroll view sets `minSize` to its own size.
	var textWidth: CGFloat = 0

	override func setFrameSize(_ newSize: NSSize) {
		super.setFrameSize(NSSize(width: max(newSize.width, textWidth), height: newSize.height))
	}
	@objc func undo(_ sender: Any?) { comparisonUndo?().undo() }
	@objc func redo(_ sender: Any?) { comparisonUndo?().redo() }

	override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
		switch item.action {
		case #selector(undo(_:)): isEditable && comparisonUndo?().canUndo == true
		case #selector(redo(_:)): isEditable && comparisonUndo?().canRedo == true
		default: super.validateUserInterfaceItem(item)
		}
	}
	/// The last row has no line break to mark.
	var endsWithGap = false

	/// The lines of the text without the gaps, with their places.
	func realLines() -> [(text: String, range: NSRange)] {
		let all = string as NSString
		var lines: [(String, NSRange)] = []
		var start = 0
		while true {
			let found = all.range(of: "\n", range: NSRange(location: start, length: all.length - start))
			let end = found.location == NSNotFound ? all.length : found.location
			let range = NSRange(location: start, length: end - start)
			// Something typed into a gap makes it a line.
			if range.length > 0 || !(found.location == NSNotFound ? endsWithGap && all.length > 0 : isGap(end)) {
				lines.append((all.substring(with: range), range))
			}
			guard found.location != NSNotFound else { return lines }
			start = end + 1
		}
	}

	private func isGap(_ lineBreak: Int) -> Bool {
		textStorage?.attribute(Self.gap, at: lineBreak, effectiveRange: nil) != nil
	}

	private func isLineBreak(_ index: Int) -> Bool {
		index >= 0 && index < (string as NSString).length && (string as NSString).character(at: index) == 0x0A
	}

	/// A gap that got text is a line from then on, also when it is split or emptied again.
	override func didChangeText() {
		let all = string as NSString
		let line = all.lineRange(for: NSRange(location: min(selectedRange().location, all.length), length: 0))
		let end = NSMaxRange(line) - 1
		if line.length > 1, isLineBreak(end), isGap(end) {
			textStorage?.removeAttribute(Self.gap, range: NSRange(location: end, length: 1))
		} else if line.length > 0, NSMaxRange(line) == all.length, !isLineBreak(end) {
			endsWithGap = false
		}
		super.didChangeText()
	}

	private func delete(_ range: NSRange) {
		guard shouldChangeText(in: range, replacementString: "") else { return }
		textStorage?.replaceCharacters(in: range, with: "")
		didChangeText()
	}

	/// Joins with the previous line also across gaps.
	override func deleteBackward(_ sender: Any?) {
		let caret = selectedRange()
		var start = caret.location - 1
		guard isEditable, caret.length == 0, isLineBreak(start), isGap(start) else { return super.deleteBackward(sender) }
		while start > 0, isLineBreak(start), isGap(start) { start -= 1 }
		delete(NSRange(location: start, length: caret.location - start))
	}

	override func deleteForward(_ sender: Any?) {
		let caret = selectedRange()
		var end = caret.location + 1
		guard isEditable, caret.length == 0, isLineBreak(caret.location), isLineBreak(end), isGap(end) else { return super.deleteForward(sender) }
		while isLineBreak(end), isGap(end) { end += 1 }
		delete(NSRange(location: caret.location, length: end - caret.location))
	}

	/// Gaps are not copied.
	override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
		let selection = selectedRange()
		guard selection.length > 0 else { return false }
		let all = string as NSString
		var text = ""
		for index in selection.location..<NSMaxRange(selection) {
			let isFiller = isLineBreak(index) && isGap(index) && (index == 0 || isLineBreak(index - 1))
			if !isFiller { text.append(all.substring(with: NSRange(location: index, length: 1))) }
		}
		pboard.clearContents()
		return pboard.setString(text, forType: .string)
	}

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
final class ChangeGutter: NSView {
	var arrows: [(block: Int, y: CGFloat)] = []
	var scrollY: CGFloat = 0 { didSet { needsDisplay = true } }
	var lineHeight: CGFloat = 16
	var onClick: ((Int) -> Void)?
	var symbol: (Int) -> String = { _ in "arrow.right" }
	override var isFlipped: Bool { true }

	private func rect(_ y: CGFloat) -> NSRect { NSRect(x: 4, y: y - scrollY, width: 20, height: lineHeight) }

	override func draw(_ dirtyRect: NSRect) {
		let config = NSImage.SymbolConfiguration(paletteColors: [.secondaryLabelColor])
		for arrow in arrows where rect(arrow.y).intersects(dirtyRect) {
			NSImage(systemSymbolName: symbol(arrow.block), accessibilityDescription: nil)?.withSymbolConfiguration(config)?
				.draw(in: rect(arrow.y).insetBy(dx: 3, dy: 1))
		}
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
	/// The new text can be typed into. `onEdit` follows a short pause, or `finishEditing`.
	var isEditable = false { didSet { rightText.isEditable = isEditable } }
	var onEdit: (() -> Void)?
	private var pendingEdit: Timer?
	private let edits = UndoManager()

	static let lineHeight: CGFloat = 16
	static let inset: CGFloat = 4
	private let left = FilledScrollView(), right = FilledScrollView()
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
		rightText.delegate = self
		rightText.comparisonUndo = { [weak self, edits] in
			// Typing not compared yet is a step too.
			self?.finishEditing()
			return edits
		}
		leftText.setAccessibilityLabel(oldLabel)
		rightText.setAccessibilityLabel(newLabel)
	}

	required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

	deinit { NotificationCenter.default.removeObserver(self) }

	static func makeColumn(_ scroll: NSScrollView) -> BandTextView {
		let view = BandTextView(frame: .zero)
		view.isEditable = false
		view.isRichText = false
		view.allowsUndo = false
		view.isAutomaticQuoteSubstitutionEnabled = false
		view.isAutomaticDashSubstitutionEnabled = false
		view.isAutomaticTextReplacementEnabled = false
		view.isAutomaticSpellingCorrectionEnabled = false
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
		let filler = base.merging([BandTextView.gap: true]) { $1 }
		let gap = NSColor.secondaryLabelColor.withAlphaComponent(0.08)
		let removed = NSColor.systemRed.withAlphaComponent(0.18), added = NSColor.systemGreen.withAlphaComponent(0.18)
		let removedWord = NSColor.systemRed.withAlphaComponent(0.4), addedWord = NSColor.systemGreen.withAlphaComponent(0.4)
		let leftString = NSMutableAttributedString(), rightString = NSMutableAttributedString()
		var leftBands: [NSColor?] = [], rightBands: [NSColor?] = []
		for (index, row) in layout.rows.enumerated() {
			let a = row.old.map { oldLines[$0] }, b = row.new.map { newLines[$0] }
			let end = index == layout.rows.count - 1 ? "" : "\n"
			let leftStart = leftString.length, rightStart = rightString.length
			leftString.append(NSAttributedString(string: (a ?? "") + end, attributes: a == nil ? filler : base))
			rightString.append(NSAttributedString(string: (b ?? "") + end, attributes: b == nil ? filler : base))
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
		// As wide as the longest line of both, so neither side stops the other one.
		let longest = (oldLines + newLines).max { $0.utf16.count < $1.utf16.count } ?? ""
		let width = ceil((longest as NSString).size(withAttributes: base).width) + 2 * (leftText.textContainerInset.width + 8)
		for view in [leftText, rightText] {
			view.textWidth = width
			view.setFrameSize(view.frame.size)
		}
		leftText.endsWithGap = layout.rows.last.map { $0.old == nil } ?? false
		rightText.endsWithGap = layout.rows.last.map { $0.new == nil } ?? false
		rightText.typingAttributes = base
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

// MARK: Typing into the new text

extension SideBySideView: NSTextViewDelegate {
	/// A break typed after a gap is not a gap.
	func textView(_ textView: NSTextView, shouldChangeTypingAttributes old: [String: Any],
	              toAttributes new: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
		new.filter { $0.key != BandTextView.gap && $0.key != .backgroundColor }
	}

	func textDidChange(_ notification: Notification) {
		pendingEdit?.invalidate()
		pendingEdit = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
			MainActor.assumeIsolated { self?.finishEditing() }
		}
	}

	/// Compares again with what was typed, the caret stays in its line.
	func finishEditing() {
		guard pendingEdit != nil else { return }
		pendingEdit?.invalidate()
		pendingEdit = nil
		// An accent waiting for its letter.
		guard !rightText.hasMarkedText() else { return textDidChange(Notification(name: NSText.didChangeNotification)) }
		let lines = rightText.realLines(), caret = rightText.selectedRange().location
		let line = lines.lastIndex { $0.range.location <= caret } ?? 0
		let column = lines.isEmpty ? 0 : min(max(caret - lines[line].range.location, 0), lines[line].range.length)
		let before = newLines
		replaceNew(lines.map(\.text), undoing: before)
		let shown = rightText.realLines()
		if shown.indices.contains(line) { rightText.setSelectedRange(NSRange(location: shown[line].range.location + column, length: 0)) }
	}

	/// Shows other new lines, which Undo takes back.
	func replaceNew(_ lines: [String], undoing before: [String]) {
		if lines != before {
			edits.registerUndo(withTarget: self) { view in
				MainActor.assumeIsolated {
					view.finishEditing()
					view.replaceNew(before, undoing: view.newLines)
				}
			}
		}
		let origin = scrollOrigin
		show(old: oldLines.joined(separator: "\n"), new: lines.joined(separator: "\n"))
		scrollOrigin = origin
		onEdit?()
	}
}
