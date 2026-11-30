import AppKit

/// Breakpoints and the line a debugger stands on: positions that follow edits, drawn behind
/// the line numbers and the text.
extension TextDocument {
	/// 0-based lines with a breakpoint.
	public var breakpointLines: [Int] {
		Set(breakpointAnchors.compactMap { anchors.offset(of: $0).map { rope.line(containing: $0) } }).sorted()
	}

	public func setBreakpoints(lines: [Int]) {
		for id in breakpointAnchors { anchors.remove(id) }
		breakpointAnchors = Set(lines.filter { $0 >= 0 && $0 < rope.lineCount }).sorted().map(anchor(line:))
		redrawDebugMarks()
	}

	public func toggleBreakpoint(line: Int) {
		guard line >= 0, line < rope.lineCount else { return }
		let on = breakpointAnchors.filter { anchors.offset(of: $0).map { rope.line(containing: $0) } == line }
		if on.isEmpty {
			breakpointAnchors.append(anchor(line: line))
		} else {
			for id in on { anchors.remove(id) }
			breakpointAnchors.removeAll(where: on.contains)
		}
		redrawDebugMarks()
		onBreakpointToggle?()
	}

	/// The line the debugger stands on (0-based); nil removes the mark.
	public func showExecution(line: Int?) {
		if let executionAnchor { anchors.remove(executionAnchor) }
		executionAnchor = line.flatMap { $0 >= 0 && $0 < rope.lineCount ? anchor(line: $0) : nil }
		redrawDebugMarks()
	}

	public var executionLine: Int? {
		executionAnchor.flatMap { anchors.offset(of: $0) }.map { rope.line(containing: $0) }
	}

	/// At the first character of the line's code, so that text inserted before it takes the
	/// mark along.
	private func anchor(line: Int) -> AnchorID {
		let range = rope.lineRange(line)
		let indent = rope.bytes(in: range).prefix { $0 == 0x20 || $0 == 0x09 }.count
		return anchors.add(at: range.lowerBound + indent, bias: .after)
	}

	private func redrawDebugMarks() {
		for view in views {
			view.needsDisplay = true
			view.gutter?.needsDisplay = true
		}
	}
}

extension EditorView {
	/// A tag behind the number of each line with a breakpoint, a band on the debugger's line.
	func drawBreakpoints(_ ctx: CGContext, in rect: NSRect, width: CGFloat) {
		let marked = document.breakpointLines, current = document.executionLine
		guard !marked.isEmpty || current != nil else { return }
		let shown = Set(lines(inY: rect.minY, rect.maxY))
		if let current, shown.contains(current) {
			ctx.setFillColor(NSColor.systemGreen.withAlphaComponent(0.35).cgColor)
			ctx.fill(CGRect(x: 0, y: y(ofLine: current), width: width, height: lineHeight))
		}
		ctx.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.45).cgColor)
		for line in marked where shown.contains(line) && !display.isHidden(line) {
			// Between the problem dots and the fold markers, with a point towards the text.
			let box = CGRect(x: Self.breakpointLeading, y: y(ofLine: line) + 1,
			                 width: width - Self.breakpointLeading - 13, height: lineHeight - 2)
			ctx.beginPath()
			ctx.move(to: CGPoint(x: box.minX, y: box.minY))
			ctx.addLine(to: CGPoint(x: box.maxX - 5, y: box.minY))
			ctx.addLine(to: CGPoint(x: box.maxX, y: box.midY))
			ctx.addLine(to: CGPoint(x: box.maxX - 5, y: box.maxY))
			ctx.addLine(to: CGPoint(x: box.minX, y: box.maxY))
			ctx.closePath()
			ctx.fillPath()
		}
	}

	private static let breakpointLeading: CGFloat = 15

	func drawExecutionLine(_ ctx: CGContext, lines: ClosedRange<Int>) {
		guard let line = document.executionLine, lines.contains(line), !display.isHidden(line) else { return }
		ctx.setFillColor(NSColor.systemGreen.withAlphaComponent(0.22).cgColor)
		ctx.fill(CGRect(x: 0, y: y(ofLine: line), width: bounds.width, height: lineHeight))
	}

	/// Run › Toggle Breakpoint, on the caret's line.
	@objc public func toggleBreakpoint(_ sender: Any?) {
		guard document.allowsBreakpoints else { return NSSound.beep() }
		document.toggleBreakpoint(line: rope.line(containing: caret))
	}
}
