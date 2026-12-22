import AppKit

/// One character of a highlighted pair. The line is kept to redraw it after an edit moved it.
struct PairMark: Equatable {
	let offset: Int
	let line: Int
}

/// The bracket or quote at the caret and its counterpart get a frame, in files with a language.
extension EditorView {
	func updatePairMarks() {
		var marks: [PairMark] = []
		let selection = selections.primary
		if selections.all.count == 1, selection.isEmpty, let language, let highlighter,
		   let pair = PairMatcher(rope: rope, language: language, highlighter: highlighter).pair(at: selection.head) {
			marks = [pair.open, pair.close].map { PairMark(offset: $0, line: rope.line(containing: $0)) }
		}
		guard marks != pairMarks else { return }
		for line in Set((pairMarks + marks).map(\.line)) where line < rope.lineCount && !display.isHidden(line) {
			setNeedsDisplay(lineRect(line))
		}
		pairMarks = marks
	}

	func drawPairMarks(_ ctx: CGContext, lines: ClosedRange<Int>) {
		guard !pairMarks.isEmpty else { return }
		let color = NSColor.controlAccentColor
		ctx.setFillColor(color.withAlphaComponent(highContrast ? 0.5 : 0.3).cgColor)
		ctx.setStrokeColor(color.withAlphaComponent(highContrast ? 1 : 0.8).cgColor)
		ctx.setLineWidth(1)
		for mark in pairMarks where mark.offset < rope.byteCount {
			for rect in rangeRects(mark.offset..<(mark.offset + 1), lines: lines) {
				let frame = rect.insetBy(dx: -0.5, dy: 1.5)
				ctx.addPath(CGPath(roundedRect: frame, cornerWidth: 2, cornerHeight: 2, transform: nil))
				ctx.drawPath(using: .fillStroke)
			}
		}
	}
}
