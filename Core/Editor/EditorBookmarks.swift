import AppKit

/// Bookmarks: lines the user marks to come back to. Positions that follow edits, drawn as a
/// ribbon in the gutter.
extension TextDocument {
	/// 0-based lines, ascending, one per line.
	public var bookmarkLines: [Int] {
		Set(bookmarkAnchors.compactMap { anchors.offset(of: $0).map { rope.line(containing: $0) } }).sorted()
	}

	public func setBookmarks(lines: [Int]) {
		for id in bookmarkAnchors { anchors.remove(id) }
		bookmarkAnchors = Set(lines).filter { $0 >= 0 && $0 < rope.lineCount }.sorted()
			.map { anchors.add(at: rope.lineRange($0).lowerBound, bias: .after) }
		redrawBookmarks()
	}

	/// Sets or removes the bookmark of a line (0-based).
	public func toggleBookmark(line: Int) {
		guard line >= 0, line < rope.lineCount else { return }
		let on = bookmarkAnchors.filter { anchors.offset(of: $0).map { rope.line(containing: $0) } == line }
		if on.isEmpty {
			bookmarkAnchors.append(anchors.add(at: rope.lineRange(line).lowerBound, bias: .after))
		} else {
			for id in on { anchors.remove(id) }
			bookmarkAnchors.removeAll { on.contains($0) }
		}
		redrawBookmarks()
		onBookmarkChange?()
	}

	private func redrawBookmarks() {
		for view in views { view.gutter?.needsDisplay = true }
	}
}

extension EditorView {
	/// Navigate › Toggle Bookmark, on the caret's line.
	@objc public func toggleBookmark(_ sender: Any?) {
		guard document.onBookmarkChange != nil else { return NSSound.beep() }
		document.toggleBookmark(line: rope.line(containing: caret))
	}

	/// A ribbon between the problem dots and the number of each bookmarked line.
	func drawBookmarks(_ ctx: CGContext, in rect: NSRect) {
		let marked = document.bookmarkLines
		guard !marked.isEmpty else { return }
		let shown = Set(lines(inY: rect.minY, rect.maxY))
		ctx.setFillColor(NSColor.systemPurple.cgColor)
		for line in marked where shown.contains(line) && !display.isHidden(line) {
			let top = y(ofLine: line) + 2, bottom = top + lineHeight - 4, left: CGFloat = 17
			ctx.addLines(between: [CGPoint(x: left, y: top), CGPoint(x: left + 6, y: top), CGPoint(x: left + 6, y: bottom),
			                       CGPoint(x: left + 3, y: bottom - 3), CGPoint(x: left, y: bottom)])
			ctx.fillPath()
		}
	}
}
