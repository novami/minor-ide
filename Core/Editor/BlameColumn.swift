import AppKit

extension Notification.Name {
	static let editorBlameDidChange = Notification.Name("MinorIDE.editorBlameDidChange")
}

/// Git › Annotate with Git Blame: a column left of the gutter with the author and date of the
/// commit that last changed each line. It comes from the blame of HEAD, mapped to the current lines
/// through the change gutter, so it follows edits without running Git again. A line that is changed
/// or new says it is not committed yet.
extension EditorView {
	/// What the column shows of the author.
	public enum BlameAuthor: String, Sendable {
		case name, email, both
	}

	public static var showsBlameColumn = false {
		didSet { if showsBlameColumn != oldValue { NotificationCenter.default.post(name: .editorBlameDidChange, object: nil) } }
	}

	public static var blameAuthor = BlameAuthor.name {
		didSet { if blameAuthor != oldValue { NotificationCenter.default.post(name: .editorBlameDidChange, object: nil) } }
	}

	private static let columnPadding: CGFloat = 8
	private static let maxColumnWidth: CGFloat = 260

	private static let shortDate: DateFormatter = {
		let f = DateFormatter()
		f.dateStyle = .short
		f.timeStyle = .none
		return f
	}()

	private static let fullDate: DateFormatter = {
		let f = DateFormatter()
		f.dateStyle = .medium
		f.timeStyle = .short
		return f
	}()

	func observeBlameSetting() {
		blameObserver = NotificationCenter.default.addObserver(forName: .editorBlameDidChange, object: nil, queue: .main) { [weak self] _ in
			MainActor.assumeIsolated { self?.refreshAnnotateColumn() }
		}
	}

	private var annotateFont: NSFont { .systemFont(ofSize: max(10, font.pointSize - 2)) }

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

	private func annotation(for info: GitBlameLine) -> String {
		guard info.isCommitted else { return Strings.git.notCommitted }
		let who = switch Self.blameAuthor {
		case .name: info.author
		case .email: info.email.isEmpty ? info.author : info.email
		case .both: info.email.isEmpty ? info.author : "\(info.author) <\(info.email)>"
		}
		return who + "  " + Self.shortDate.string(from: info.date)
	}

	/// The commit of a line in full, as a tooltip.
	func blameDescription(line: Int) -> String? {
		guard Self.showsBlameColumn, let info = blameLine(line), info.isCommitted else { return nil }
		let who = info.email.isEmpty ? info.author : "\(info.author) <\(info.email)>"
		return "\(info.shortHash)\n\(who)\n\(Self.fullDate.string(from: info.date))\n\(info.summary)"
	}

	/// Sizes the column to the longest text, or hides it.
	func refreshAnnotateColumn() {
		var width: CGFloat = 0
		let blame = document.blame
		if Self.showsBlameColumn, !blame.isEmpty {
			let attributes: [NSAttributedString.Key: Any] = [.font: annotateFont]
			var seen = Set<String>()
			for info in blame where seen.insert(info.hash).inserted {
				width = max(width, (annotation(for: info) as NSString).size(withAttributes: attributes).width)
			}
			width = min(ceil(width) + 4, Self.maxColumnWidth) + 2 * Self.columnPadding
		}
		annotateWidth = width
		// Also when only the font changed: the gutter's own width follows it.
		gutter?.ruleThickness = gutterWidth + width
		gutter?.needsDisplay = true
	}

	/// Draws the column in `width` points at the left edge of the gutter, `rect` is in editor coordinates.
	func drawAnnotations(_ ctx: CGContext, in rect: NSRect, width: CGFloat) {
		let shown = lines(inY: rect.minY, rect.maxY)
		guard width > 0, !shown.isEmpty, !document.blame.isEmpty else { return }
		ctx.setStrokeColor(NSColor.separatorColor.cgColor)
		ctx.setLineWidth(1)
		ctx.move(to: CGPoint(x: width - 0.5, y: rect.minY))
		ctx.addLine(to: CGPoint(x: width - 0.5, y: rect.maxY))
		ctx.strokePath()
		let attributes: [NSAttributedString.Key: Any] = [.font: annotateFont, .foregroundColor: NSColor.secondaryLabelColor]
		let dim: [NSAttributedString.Key: Any] = [.font: annotateFont, .foregroundColor: NSColor.tertiaryLabelColor]
		let available = width - 2 * Self.columnPadding
		var previous: String?
		for line in shown where !display.isHidden(line) {
			let info = blameLine(line)
			let text = info.map(annotation(for:)) ?? Strings.git.notCommitted
			// The same commit on the next lines is not repeated.
			let key = info?.hash ?? ""
			defer { previous = key }
			if key == previous, !key.isEmpty, shown.contains(line - 1) { continue }
			var ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: info == nil ? dim : attributes))
			if CTLineGetTypographicBounds(ctLine, nil, nil, nil) > available,
			   let cut = CTLineCreateTruncatedLine(ctLine, available, .end, nil) { ctLine = cut }
			LineLayout.withBaseline(ctx, CGPoint(x: Self.columnPadding, y: y(ofLine: line) + ascent + 1)) { CTLineDraw(ctLine, ctx) }
		}
	}
}
