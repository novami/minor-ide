import AppKit
import MinorUI

/// A frame with round corners on the background of text.
class RoundedBox: NSBox {
	init(around content: NSView) {
		super.init(frame: .zero)
		boxType = .custom
		titlePosition = .noTitle
		borderWidth = 1
		borderColor = .separatorColor
		cornerRadius = 8
		fillColor = .textBackgroundColor
		contentViewMargins = .zero
		let area = NSView()
		area.wantsLayer = true
		area.layer?.cornerRadius = 7
		area.layer?.masksToBounds = true
		contentView = area
		content.translatesAutoresizingMaskIntoConstraints = false
		area.addSubview(content)
		NSLayoutConstraint.activate([
			content.topAnchor.constraint(equalTo: area.topAnchor),
			content.leadingAnchor.constraint(equalTo: area.leadingAnchor),
			content.trailingAnchor.constraint(equalTo: area.trailingAnchor),
			content.bottomAnchor.constraint(equalTo: area.bottomAnchor),
		])
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }
}

/// What to know before the change is made.
final class RemarkBox: NSBox {
	private let label = NSTextField(wrappingLabelWithString: "")

	var text: String {
		get { label.stringValue }
		set { label.stringValue = newValue }
	}

	init() {
		super.init(frame: .zero)
		boxType = .custom
		titlePosition = .noTitle
		borderWidth = 0
		cornerRadius = 8
		fillColor = .systemOrange.withAlphaComponent(0.14)
		contentViewMargins = .zero
		label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		label.isSelectable = false
		label.setContentCompressionResistancePriority(.required, for: .vertical)
		label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		let icon = NSImageView(image: NSImage(systemSymbolName: "info.circle.fill", accessibilityDescription: nil) ?? NSImage())
		icon.contentTintColor = .systemOrange
		icon.symbolConfiguration = .init(pointSize: 13, weight: .regular)
		let area = NSView()
		contentView = area
		for view in [icon, label] as [NSView] {
			view.translatesAutoresizingMaskIntoConstraints = false
			area.addSubview(view)
		}
		NSLayoutConstraint.activate([
			icon.leadingAnchor.constraint(equalTo: area.leadingAnchor, constant: 10),
			icon.topAnchor.constraint(equalTo: area.topAnchor, constant: 7),
			icon.widthAnchor.constraint(equalToConstant: 16),
			label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
			label.trailingAnchor.constraint(equalTo: area.trailingAnchor, constant: -10),
			label.topAnchor.constraint(equalTo: area.topAnchor, constant: 8),
			label.bottomAnchor.constraint(equalTo: area.bottomAnchor, constant: -8),
		])
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }
}

/// A few lines of a file in a frame: its path, line numbers, colors of the language and the marked place.
final class CodePreview: RoundedBox {
	private let lines = PreviewLines()

	init() { super.init(around: lines) }

	func show(_ rope: Rope, path: String, line: Int, marks: [Range<Int>]) {
		let last = max(rope.lineCount - 1, 0), shown = max(0, line - PreviewLines.around)...min(last, max(0, line) + PreviewLines.around)
		let colors = Self.tokens(shown, of: rope, path: path)
		var texts: [PreviewLines.Line] = []
		for (at, number) in shown.enumerated() {
			let range = rope.lineRange(number), end = rope.scalarBoundary(atOrBefore: min(range.upperBound, range.lowerBound + 400))
			var bytes = rope.bytes(in: range.lowerBound..<end)
			while let byte = bytes.last, byte == 0x0A || byte == 0x0D { bytes.removeLast() }
			var marked: [Range<Int>] = []
			for mark in marks where number == line && !mark.isEmpty && mark.lowerBound >= range.lowerBound && mark.upperBound <= range.lowerBound + bytes.count {
				marked.append(mark.lowerBound - range.lowerBound..<mark.upperBound - range.lowerBound)
			}
			texts.append(.init(number: number + 1, bytes: bytes, tokens: colors[at], marks: marked, isCurrent: number == line))
		}
		lines.show(texts, title: path)
	}

	/// Read from the start of the file, where the lines may be inside of something longer.
	private static func tokens(_ shown: ClosedRange<Int>, of rope: Rope, path: String) -> [[Token]] {
		guard rope.byteCount <= 1 << 18, let lexer = Languages.language(forPath: path)?.lexer else { return shown.map { _ in [] } }
		var state = LexState.start, result: [[Token]] = []
		for line in 0...shown.upperBound {
			var tokens: [Token] = []
			lexer.lex(rope.bytes(in: rope.lineRange(line)).prefix { $0 != 0x0A && $0 != 0x0D }, state: &state, tokens: &tokens)
			if shown.contains(line) { result.append(tokens) }
		}
		return result
	}
}

private final class PreviewLines: NSView {
	struct Line {
		let number: Int
		let bytes: [UInt8]
		let tokens: [Token]
		let marks: [Range<Int>]
		let isCurrent: Bool
	}

	static let around = 2
	private static let lineHeight: CGFloat = 18, titleHeight: CGFloat = 24, margin: CGFloat = 6

	private var lines: [Line] = []
	private var title = ""

	override var isFlipped: Bool { true }
	override var intrinsicContentSize: NSSize {
		NSSize(width: NSView.noIntrinsicMetric, height: Self.titleHeight + 2 * Self.margin + CGFloat(2 * Self.around + 1) * Self.lineHeight)
	}

	override init(frame: NSRect) {
		super.init(frame: frame)
		setContentHuggingPriority(.required, for: .vertical)
		setContentCompressionResistancePriority(.required, for: .vertical)
		setAccessibilityElement(true)
		setAccessibilityRole(.staticText)
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }

	func show(_ lines: [Line], title: String) {
		(self.lines, self.title) = (lines, title)
		setAccessibilityValue(title + "\n" + lines.map { String(decoding: $0.bytes, as: UTF8.self) }.joined(separator: "\n"))
		needsDisplay = true
	}

	override func draw(_ dirtyRect: NSRect) {
		let font = MinorMetrics.list.codeFont, small = NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
		let truncated = NSMutableParagraphStyle()
		truncated.lineBreakMode = .byTruncatingMiddle
		NSColor.quaternarySystemFill.setFill()
		NSRect(x: 0, y: 0, width: bounds.width, height: Self.titleHeight).fill()
		(title as NSString).draw(in: NSRect(x: 10, y: 5, width: bounds.width - 20, height: Self.titleHeight - 6), withAttributes: [
			.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: truncated,
		])
		NSColor.separatorColor.setFill()
		NSRect(x: 0, y: Self.titleHeight, width: bounds.width, height: 1).fill()
		let numbers = lines.map { NSAttributedString(string: String($0.number), attributes: [.font: small, .foregroundColor: $0.isCurrent ? NSColor.labelColor : NSColor.tertiaryLabelColor]) }
		let gutter = 10 + ceil(numbers.map { $0.size().width }.max() ?? 0)
		let written: [Line] = lines.filter { line in line.bytes.contains { !$0.isASCIISpace } }
		let indents: [Int] = written.map { Self.indent($0.bytes).count }
		let indent = indents.min() ?? 0
		for (at, line) in lines.enumerated() {
			let y = Self.titleHeight + Self.margin + CGFloat(at) * Self.lineHeight
			if line.isCurrent {
				NSColor.controlAccentColor.withAlphaComponent(0.1).setFill()
				NSRect(x: 0, y: y, width: bounds.width, height: Self.lineHeight).fill()
			}
			numbers[at].draw(at: NSPoint(x: gutter - numbers[at].size().width, y: y + 2))
			let text = text(line, from: min(indent, Self.indent(line.bytes).count), font)
			text.draw(with: NSRect(x: gutter + 12, y: y + 1, width: bounds.width - gutter - 20, height: Self.lineHeight), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
		}
	}

	private static func indent(_ bytes: [UInt8]) -> ArraySlice<UInt8> { bytes.prefix { $0 == 0x20 || $0 == 0x09 } }

	/// The line without the first `indent` bytes, colored, with its marks.
	private func text(_ line: Line, from indent: Int, _ font: NSFont) -> NSAttributedString {
		let style = NSMutableParagraphStyle(), marked = NSColor.findHighlightColor.withAlphaComponent(0.35)
		style.lineBreakMode = .byTruncatingTail
		style.tabStops = []
		style.defaultTabInterval = 4 * ("0" as NSString).size(withAttributes: [.font: font]).width
		let result = NSMutableAttributedString()
		// Every place where the look may change. Tokens and marks never split a character.
		var places: Set<Int> = [indent, line.bytes.count]
		for token in line.tokens { places.formUnion([token.start, token.start + token.length]) }
		for mark in line.marks { places.formUnion([mark.lowerBound, mark.upperBound]) }
		let cuts: [Int] = places.filter { $0 >= indent && $0 <= line.bytes.count }.sorted()
		for (from, to) in zip(cuts, cuts.dropFirst()) {
			let kind = line.tokens.last { $0.start <= from && from < $0.start + $0.length }?.kind
			let color: NSColor = kind.flatMap { MarkupText.color($0, effectiveAppearance) } ?? .labelColor
			var attributes: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: style, .foregroundColor: color]
			if line.marks.contains(where: { $0.contains(from) }) {
				attributes[.backgroundColor] = marked
				attributes[.font] = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
			}
			result.append(NSAttributedString(string: String(decoding: line.bytes[from..<to], as: UTF8.self), attributes: attributes))
		}
		return result
	}
}

/// The title of a group stands on a band of its color. The selection keeps the colors of the text readable.
final class ChangeRowView: NSTableRowView {
	var tint: NSColor?

	override var isEmphasized: Bool {
		get { false }
		set { _ = newValue }
	}

	override func drawBackground(in dirtyRect: NSRect) {
		guard let tint else { return super.drawBackground(in: dirtyRect) }
		tint.withAlphaComponent(0.14).setFill()
		bounds.fill()
	}
}

/// A change: its place and line, for one that is not certain with a tick and the reason. Or the title of a group.
final class ChangeCell: NSTableCellView {
	let tick = NSButton(checkboxWithTitle: "", target: nil, action: nil)
	private let icon = NSImageView()
	private let text = NSTextField(labelWithString: "")
	private let note = NSTextField(labelWithString: "")
	private let badge = NSBox()
	private var leading: NSLayoutConstraint?
	/// Around the reason, without one the line takes the space.
	private var beside: [NSLayoutConstraint] = []

	init() {
		super.init(frame: .zero)
		text.lineBreakMode = .byTruncatingTail
		text.maximumNumberOfLines = 1
		text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		note.font = .systemFont(ofSize: 10, weight: .medium)
		note.textColor = .secondaryLabelColor
		note.setContentHuggingPriority(.required, for: .horizontal)
		badge.boxType = .custom
		badge.titlePosition = .noTitle
		badge.borderWidth = 0
		badge.cornerRadius = 7
		badge.fillColor = .quaternarySystemFill
		badge.contentViewMargins = .zero
		tick.controlSize = .small
		icon.symbolConfiguration = .init(pointSize: 12, weight: .medium)
		for view in [tick, icon, text, badge, note] as [NSView] {
			view.translatesAutoresizingMaskIntoConstraints = false
			addSubview(view)
			view.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
		}
		textField = text
		let leading = text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8)
		self.leading = leading
		beside = [note.leadingAnchor.constraint(greaterThanOrEqualTo: text.trailingAnchor, constant: 15), trailingAnchor.constraint(equalTo: note.trailingAnchor, constant: 15)]
		NSLayoutConstraint.activate(beside + [
			leading,
			tick.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 28),
			icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
			badge.heightAnchor.constraint(equalToConstant: 15),
			badge.leadingAnchor.constraint(equalTo: note.leadingAnchor, constant: -7),
			badge.trailingAnchor.constraint(equalTo: note.trailingAnchor, constant: 7),
		])
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

	func show(title: String, isCertain: Bool, tick all: NSControl.StateValue?) {
		text.attributedStringValue = NSAttributedString(string: title, attributes: [
			.font: NSFont.systemFont(ofSize: MinorMetrics.list.fontSize, weight: .semibold), .foregroundColor: NSColor.labelColor,
		])
		text.toolTip = nil
		icon.image = NSImage(systemSymbolName: isCertain ? "checkmark.circle.fill" : "questionmark.circle.fill", accessibilityDescription: nil)
		icon.contentTintColor = isCertain ? .systemGreen : .systemOrange
		note.stringValue = ""
		(tick.isHidden, icon.isHidden, badge.isHidden) = (all == nil, false, true)
		tick.allowsMixedState = true
		tick.state = all ?? .off
		tick.setAccessibilityLabel(title)
		leading?.constant = all == nil ? 28 : 48
	}

	/// `tick` is nil for a place that cannot change.
	func show(_ line: NSAttributedString, note reason: String?, tick isChosen: Bool?, indent: CGFloat) {
		text.attributedStringValue = line
		text.toolTip = line.string
		note.stringValue = reason ?? ""
		for space in beside { space.constant = reason == nil ? 2 : 15 }
		(tick.isHidden, icon.isHidden, badge.isHidden) = (isChosen == nil, true, reason == nil)
		tick.allowsMixedState = false
		tick.state = isChosen == true ? .on : .off
		tick.setAccessibilityLabel(line.string)
		leading?.constant = indent
	}
}

/// The space bar ticks the selected row.
final class ToggleTable: NSTableView {
	var onToggle: ((Int) -> Void)?

	override func keyDown(with event: NSEvent) {
		if event.charactersIgnoringModifiers == " ", selectedRow >= 0 { onToggle?(selectedRow) } else { super.keyDown(with: event) }
	}
}
