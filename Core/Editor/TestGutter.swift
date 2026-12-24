import AppKit

/// A small arrow in the gutter where a test starts. The mark of a problem on that line covers it.
extension EditorView {
	func drawTestPoints(_ ctx: CGContext, in rect: NSRect) {
		guard !document.testPoints.isEmpty else { return }
		let lines = lines(inY: rect.minY, rect.maxY)
		guard let first = lines.first, let last = lines.last else { return }
		let shown = Set(lines), problems = worstDiagnostics(lines: first...last)
		let size = min(8, lineHeight - 4)
		ctx.setFillColor(NSColor.systemGreen.cgColor)
		for point in document.testPoints where shown.contains(point.line) && !display.isHidden(point.line) && problems[point.line] == nil {
			let left = Self.diagnosticDotX - size / 2, middle = y(ofLine: point.line) + lineHeight / 2
			ctx.addLines(between: [CGPoint(x: left, y: middle - size / 2), CGPoint(x: left + size, y: middle), CGPoint(x: left, y: middle + size / 2)])
			ctx.closePath()
			ctx.fillPath()
		}
	}
}

extension TextDocument {
	func scheduleTestSearch(after delay: Duration = .milliseconds(400)) {
		testSearch?.cancel()
		guard let testFinder else {
			testPoints = []
			return
		}
		testSearch = Task { [weak self] in
			if delay > .zero { try? await Task.sleep(for: delay) }
			guard !Task.isCancelled, let rope = self?.rope, let version = self?.version else { return }
			let found = await Task.detached(priority: .utility) { testFinder(rope.bytes(in: 0..<rope.byteCount)) }.value
			// Edited meanwhile: looked for again.
			guard !Task.isCancelled, let self, self.version == version else { return }
			testPoints = found
		}
	}

	/// The marks go with their lines until the tests are looked for again.
	func moveTestPoints(_ edit: Edit) {
		guard testFinder != nil else { return }
		let shift = edit.newLastLine - edit.lastLine
		if shift != 0, !testPoints.isEmpty {
			testPoints = testPoints.compactMap { point in
				var point = point
				if point.line > edit.lastLine || (point.line == edit.lastLine && point.line != edit.firstLine) { point.line += shift }
				return point.line >= 0 && point.line < rope.lineCount ? point : nil
			}
		}
		scheduleTestSearch()
	}
}
