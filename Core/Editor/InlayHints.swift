import AppKit

/// Text shown between the characters of the code that is not in the file: the name of a parameter
/// before its argument, the type of a variable after its name.
nonisolated public struct InlayHint: Equatable, Sendable {
	/// Byte offset of the character it stands before.
	public var offset: Int
	public let label: String

	public init(offset: Int, label: String) {
		self.offset = offset
		self.label = label
	}

	static let maxLabel = 40

	/// Cut short, a type of Go can be a whole structure.
	static func shortened(_ label: String) -> String { label.count > maxLabel ? label.prefix(maxLabel - 1) + "…" : label }
}

extension TextDocument {
	/// Sorted by offset.
	public func setInlayHints(_ new: [InlayHint]) {
		let new = new.filter { $0.offset <= rope.byteCount && !$0.label.isEmpty }.sorted { $0.offset < $1.offset }
		guard new != inlayHints else { return }
		func byLine(_ hints: [InlayHint]) -> [Int: [InlayHint]] { Dictionary(grouping: hints) { rope.line(containing: min($0.offset, rope.byteCount)) } }
		let old = byLine(inlayHints), lines = byLine(new)
		inlayHints = new
		widestHints = lines.values.map { $0.reduce(0) { $0 + $1.label.count + 2 } }.max() ?? 0
		guard EditorView.showsInlayHints else { return }
		let changed = Set(old.keys).union(lines.keys).filter { old[$0] != lines[$0] }
		for view in views { view.hintsChanged(lines: changed) }
	}

	/// They keep their place in the text until the next ones come.
	func moveInlayHints(_ changes: ChangeSet) {
		guard !inlayHints.isEmpty else { return }
		inlayHints = inlayHints.compactMap { hint in
			guard !changes.changes.contains(where: { $0.range.lowerBound < hint.offset && hint.offset < $0.range.upperBound }) else { return nil }
			var hint = hint
			hint.offset = changes.map(hint.offset, bias: .after)
			return hint
		}
	}

	/// The hints of a line.
	func inlayHints(line: Int) -> ArraySlice<InlayHint> {
		guard !inlayHints.isEmpty else { return [] }
		let range = rope.lineRange(line)
		func first(from offset: Int) -> Int {
			var lo = 0, hi = inlayHints.count
			while lo < hi {
				let mid = (lo + hi) / 2
				if inlayHints[mid].offset < offset { lo = mid + 1 } else { hi = mid }
			}
			return lo
		}
		return inlayHints[first(from: range.lowerBound)..<first(from: range.upperBound + 1)]
	}
}

extension EditorView {
	private static let hintScale: CGFloat = 0.85
	private static let hintPadding: CGFloat = 5

	/// Hints in every editor (settings.json "inlay_hints").
	public static var showsInlayHints = true {
		didSet {
			guard showsInlayHints != oldValue else { return }
			for document in FileDocument.all { for view in document.text.views { view.hintsChanged(lines: nil) } }
		}
	}

	/// Wrapped lines have no room for them.
	private func hints(line: Int) -> ArraySlice<InlayHint> {
		Self.showsInlayHints && !document.inlayHints.isEmpty && wraps == nil ? document.inlayHints(line: line) : []
	}

	private func hintWidth(_ hint: InlayHint) -> CGFloat {
		(CGFloat(hint.label.count) * ascii.advances[0x20] * Self.hintScale).rounded(.up) + 2 * Self.hintPadding
	}

	/// Room the hints take on the widest line.
	var hintColumns: Int { Self.showsInlayHints && wraps == nil ? document.widestHints : 0 }

	/// The layout with gaps for the hints of the line.
	func withHints(_ layout: LineLayout, line: Int) -> LineLayout {
		let hints = hints(line: line)
		guard !hints.isEmpty, layout.ctLine == nil else { return layout }
		return layout.adding(gaps: hints.map { (unit(of: $0.offset, line: line), hintWidth($0)) })
	}

	func drawInlayHints(_ ctx: CGContext, lines: [Int]) {
		guard Self.showsInlayHints, !document.inlayHints.isEmpty, wraps == nil else { return }
		let font = CTFontCreateCopyWithAttributes(ctFont, CTFontGetSize(ctFont) * Self.hintScale, nil, nil)
		let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
		for line in lines {
			let hints = hints(line: line)
			guard !hints.isEmpty, layout(line).ctLine == nil else { continue }
			// Several at one place stand side by side, the last one next to the text.
			var taken: (offset: Int, width: CGFloat) = (-1, 0)
			for hint in hints.reversed() {
				let width = hintWidth(hint)
				if taken.offset != hint.offset { taken = (hint.offset, 0) }
				let right = x(of: hint.offset, line: line) - taken.width
				taken.width += width
				let box = CGRect(x: right - width + 1, y: y(ofLine: line) + 2, width: width - 2, height: lineHeight - 4)
				ctx.addPath(CGPath(roundedRect: box, cornerWidth: 3, cornerHeight: 3, transform: nil))
				ctx.setFillColor(NSColor.labelColor.withAlphaComponent(highContrast ? 0.15 : 0.07).cgColor)
				ctx.fillPath()
				let text = CTLineCreateWithAttributedString(NSAttributedString(string: hint.label, attributes: attributes))
				LineLayout.withBaseline(ctx, CGPoint(x: box.minX + Self.hintPadding - 1, y: y(ofLine: line) + ascent + 0.5)) { CTLineDraw(text, ctx) }
			}
		}
	}
}

extension LineLayout {
	/// The same line with empty places before the units, sorted by unit.
	func adding(gaps: [(unit: Int, width: CGFloat)]) -> LineLayout {
		guard ctLine == nil else { return self }
		var unitX = unitX, positions = positions
		var shift: CGFloat = 0, next = 0
		for unit in unitX.indices {
			while next < gaps.count, gaps[next].unit <= unit {
				shift += gaps[next].width
				next += 1
			}
			unitX[unit] += shift
			if unit < positions.count { positions[unit].x += shift }
		}
		return LineLayout(unitX: unitX, glyphs: glyphs, positions: positions)
	}
}
