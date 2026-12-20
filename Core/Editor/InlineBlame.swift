import AppKit

extension Notification.Name {
	static let editorInlineBlameDidChange = Notification.Name("MinorIDE.editorInlineBlameDidChange")
}

/// Who last changed the line with the caret, dimmed after its text (like PhpStorm's Annotate
/// on the current line). Comes from the blame of HEAD, mapped to the current lines through
/// the change gutter, so it follows edits without running Git again.
extension EditorView {
	/// Show the author of the caret line (settings.json "inline_blame").
	public static var showsInlineBlame = true {
		didSet { if showsInlineBlame != oldValue { NotificationCenter.default.post(name: .editorInlineBlameDidChange, object: nil) } }
	}

	private static let relativeDate: RelativeDateTimeFormatter = {
		let f = RelativeDateTimeFormatter()
		f.unitsStyle = .full
		return f
	}()

	/// The blame of a line of the current text, nil for a line that is not in HEAD (added or edited).
	func blameLine(_ line: Int) -> GitBlameLine? {
		let blame = document.blame
		guard !blame.isEmpty else { return nil }
		var shift = 0
		for change in document.gitChanges {
			if change.lines.contains(line) { return nil }
			// A deletion has empty lines at the first line after it, so it shifts that line too.
			guard change.lines.upperBound <= line else { break }
			shift += change.old.count - change.lines.count
		}
		let base = line + shift
		return blame.indices.contains(base) ? blame[base] : nil
	}

	func drawInlineBlame(_ ctx: CGContext, lines: ClosedRange<Int>) {
		guard Self.showsInlineBlame, selections.all.count == 1, selections.primary.isEmpty, !document.blame.isEmpty else { return }
		let line = rope.line(containing: caret)
		guard lines.contains(line), !display.isHidden(line), let info = blameLine(line) else { return }
		guard info.isCommitted else { return }
		let summary = info.summary.count > 90 ? info.summary.prefix(90) + "…" : Substring(info.summary)
		let text = "\(info.author), \(Self.relativeDate.localizedString(for: info.date, relativeTo: Date())) · \(summary)"
		let p = point(of: rope.lineRange(line).upperBound, line: line)
		let attributes = textAttributes.merging([.foregroundColor: NSColor.secondaryLabelColor.withAlphaComponent(0.7)]) { $1 }
		let ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
		LineLayout.withBaseline(ctx, CGPoint(x: p.x + lineHeight * 2, y: p.y + ascent + 1)) { CTLineDraw(ctLine, ctx) }
	}
}
