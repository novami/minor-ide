import AppKit

/// A breakpoint of a file. With a condition, the program stops only where it holds.
nonisolated public struct Breakpoint: Equatable, Sendable {
	public var line: Int
	/// Empty without one.
	public var condition: String
	/// Written to the output instead of stopping, with the values of the expressions in braces. Empty to stop.
	public var log: String

	public init(line: Int, condition: String = "", log: String = "") {
		self.line = line
		self.condition = condition
		self.log = log
	}
}

/// Breakpoints and the line a debugger stands on: positions that follow edits, drawn behind
/// the line numbers and the text.
extension TextDocument {
	/// By line (0-based), one per line. Where edits joined two, a condition wins.
	public var breakpoints: [Breakpoint] {
		var result: [Int: Breakpoint] = [:]
		for mark in breakpointMarks {
			guard let offset = anchors.offset(of: mark.anchor) else { continue }
			let line = rope.line(containing: offset)
			if let known = result[line], !known.condition.isEmpty || !known.log.isEmpty { continue }
			result[line] = Breakpoint(line: line, condition: mark.condition, log: mark.log)
		}
		return result.values.sorted { $0.line < $1.line }
	}

	public func setBreakpoints(_ breakpoints: [Breakpoint]) {
		for mark in breakpointMarks { anchors.remove(mark.anchor) }
		breakpointMarks = breakpoints.filter { $0.line >= 0 && $0.line < rope.lineCount }
			.map { (anchor(line: $0.line), $0.condition, $0.log) }
		redrawDebugMarks()
	}

	public func toggleBreakpoint(line: Int) {
		guard line >= 0, line < rope.lineCount else { return }
		if !removeBreakpoints(line: line) { breakpointMarks.append((anchor(line: line), "", "")) }
		redrawDebugMarks()
		onBreakpointChange?()
	}

	/// Sets the condition and the message of the line's breakpoint, adding the breakpoint where there is none.
	public func setCondition(_ condition: String, log: String = "", line: Int) {
		guard line >= 0, line < rope.lineCount else { return }
		removeBreakpoints(line: line)
		breakpointMarks.append((anchor(line: line), condition, log))
		redrawDebugMarks()
		onBreakpointChange?()
	}

	@discardableResult
	private func removeBreakpoints(line: Int) -> Bool {
		let on = Set(breakpointMarks.map(\.anchor).filter { anchors.offset(of: $0).map { rope.line(containing: $0) } == line })
		for id in on { anchors.remove(id) }
		breakpointMarks.removeAll { on.contains($0.anchor) }
		return !on.isEmpty
	}

	/// The line the debugger stands on (0-based), nil removes the mark.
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
		let marked = document.breakpoints, current = document.executionLine
		guard !marked.isEmpty || current != nil else { return }
		let shown = Set(lines(inY: rect.minY, rect.maxY))
		if let current, shown.contains(current) {
			ctx.setFillColor(NSColor.systemGreen.withAlphaComponent(0.35).cgColor)
			ctx.fill(CGRect(x: 0, y: y(ofLine: current), width: width, height: lineHeight))
		}
		for breakpoint in marked where shown.contains(breakpoint.line) && !display.isHidden(breakpoint.line) {
			// Between the problem dots and the fold markers, with a point towards the text.
			let box = CGRect(x: Self.breakpointLeading, y: y(ofLine: breakpoint.line) + 1,
			                 width: width - Self.breakpointLeading - 13, height: lineHeight - 2)
			let tag = CGMutablePath()
			tag.addLines(between: [CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX - 5, y: box.minY),
			                       CGPoint(x: box.maxX, y: box.midY), CGPoint(x: box.maxX - 5, y: box.maxY),
			                       CGPoint(x: box.minX, y: box.maxY)])
			tag.closeSubpath()
			let logs = !breakpoint.log.isEmpty, isConditional = logs || !breakpoint.condition.isEmpty
			let color = logs ? NSColor.systemPurple : isConditional ? .systemOrange : .controlAccentColor
			ctx.addPath(tag)
			ctx.setFillColor(color.withAlphaComponent(0.45).cgColor)
			ctx.fillPath()
			// Told apart by more than the color.
			if isConditional {
				ctx.addPath(tag)
				ctx.setStrokeColor(color.cgColor)
				ctx.setLineWidth(1.5)
				ctx.strokePath()
			}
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

	/// Run › Breakpoint Condition…, on the caret's line.
	@objc public func editBreakpointCondition(_ sender: Any?) { editBreakpoint(sender, log: false) }

	/// Run › Log at Breakpoint…: what is written there instead of stopping.
	@objc public func editBreakpointLog(_ sender: Any?) { editBreakpoint(sender, log: true) }

	private func editBreakpoint(_ sender: Any?, log: Bool) {
		guard document.allowsBreakpoints else { return NSSound.beep() }
		let line = (sender as? NSMenuItem)?.representedObject as? Int ?? rope.line(containing: caret)
		guard let gutter, line < rope.lineCount else { return }
		if !visibleRect.contains(CGPoint(x: visibleRect.midX, y: y(ofLine: line) + lineHeight / 2)) { reveal(line: line) }
		let popover = NSPopover()
		popover.behavior = .transient
		popover.contentViewController = BreakpointConditionController(editor: self, line: line, log: log, popover: popover)
		let top = gutter.convert(CGPoint(x: 0, y: y(ofLine: line)), from: self).y
		popover.show(relativeTo: NSRect(x: 0, y: top, width: gutter.bounds.width, height: lineHeight),
		             of: gutter, preferredEdge: .maxX)
	}
}

/// Content of the condition popover. Return saves, Escape closes.
@MainActor
final class BreakpointConditionController: NSViewController {
	private weak var editor: EditorView?
	private weak var popover: NSPopover?
	private let line: Int
	private let field = NSTextField(), logField = NSTextField()
	private let log: Bool

	init(editor: EditorView, line: Int, log: Bool = false, popover: NSPopover?) {
		self.editor = editor
		self.line = line
		self.log = log
		self.popover = popover
		super.init(nibName: nil, bundle: nil)
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }

	override func loadView() {
		let label = NSTextField(labelWithString: Strings.debug.conditionTitle(line: line + 1))
		label.font = .boldSystemFont(ofSize: NSFont.smallSystemFontSize)
		let present = editor?.document.breakpoints.first { $0.line == line }
		field.stringValue = present?.condition ?? ""
		logField.stringValue = present?.log ?? ""
		field.placeholderString = Strings.debug.conditionHint
		let logLabel = NSTextField(labelWithString: Strings.debug.logTitle)
		logLabel.font = .boldSystemFont(ofSize: NSFont.smallSystemFontSize)
		logField.placeholderString = Strings.debug.logHint(example: "id = {id}")
		for (field, label) in [(field, label), (logField, logLabel)] {
			field.keepOnOneLine()
			field.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
			field.setAccessibilityLabel(label.stringValue)
			// The field itself saves on Return: showing a popover can drop a button's key.
			field.target = self
			field.action = #selector(save(_:))
			field.cell?.sendsActionOnEndEditing = false
			field.widthAnchor.constraint(equalToConstant: 280).isActive = true
		}
		let save = NSButton(title: Strings.common.ok, target: self, action: #selector(save(_:)))
		save.controlSize = .small
		let stack = NSStackView(views: [label, field, logLabel, logField, save])
		stack.orientation = .vertical
		stack.alignment = .leading
		stack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
		view = stack
	}

	override func viewDidAppear() {
		super.viewDidAppear()
		view.window?.makeKey()
		view.window?.makeFirstResponder(log ? logField : field)
	}

	@objc private func save(_ sender: Any?) {
		editor?.document.setCondition(field.stringValue.trimmingCharacters(in: .whitespaces), log: logField.stringValue.trimmingCharacters(in: .whitespaces), line: line)
		popover?.performClose(nil)
	}
}
