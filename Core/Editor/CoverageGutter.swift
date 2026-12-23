import AppKit

/// Lines the tests ran, at the edge of the gutter next to the text: a thin green bar, a wide red one
/// where no test came.
extension EditorView {
	func drawCoverage(_ ctx: CGContext, in rect: NSRect, rightEdge: CGFloat) {
		let marks = document.coverage
		guard !marks.isEmpty else { return }
		for line in lines(inY: rect.minY, rect.maxY) where !display.isHidden(line) {
			guard let ran = marks[line] else { continue }
			let top = y(ofLine: line), width: CGFloat = ran ? 2 : 4
			let height = line + 1 < rope.lineCount ? max(y(ofLine: line + 1) - top, lineHeight) : lineHeight
			ctx.setFillColor((ran ? NSColor.systemGreen : .systemRed).cgColor)
			ctx.fill(CGRect(x: rightEdge - width, y: top, width: width, height: height))
		}
	}
}

extension TextDocument {
	/// An edited line says nothing any more, those below it move.
	func moveCoverage(_ edit: Edit) {
		guard !coverage.isEmpty else { return }
		if edit.sameLines {
			for line in edit.editedLines { coverage[line] = nil }
			return
		}
		let shift = edit.newLastLine - edit.lastLine
		var moved: [Int: Bool] = [:]
		for (line, ran) in coverage {
			if line < edit.firstLine { moved[line] = ran } else if line > edit.lastLine { moved[line + shift] = ran }
		}
		coverage = moved
	}
}
