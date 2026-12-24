import AppKit

/// The other places of the name at the caret get a quiet background. Names are compared as text:
/// `$user` is another one than `user`, and strings and comments do not count.
extension EditorView {
	/// Longer files are not searched with every stop of the caret.
	private static let maxSearched = 4 << 20
	private static let maxOccurrences = 2000

	/// Looks for them once the caret stands still.
	func scheduleOccurrences() {
		occurrenceSearch?.cancel()
		if !occurrences.isEmpty, !occurrences.contains(where: { $0.lowerBound <= selections.primary.head && selections.primary.head <= $0.upperBound }) {
			setOccurrences([])
		}
		guard language != nil, selections.count == 1, selections.primary.isEmpty, !document.isSimplified, rope.byteCount <= Self.maxSearched else { return setOccurrences([]) }
		occurrenceSearch = Task { [weak self] in
			try? await Task.sleep(for: .milliseconds(200))
			guard !Task.isCancelled, let self else { return }
			setOccurrences(findOccurrences())
		}
	}

	func findOccurrences() -> [Range<Int>] {
		let word = rope.wordRange(at: selections.primary.head)
		guard let (first, _) = rope.scalar(at: word.lowerBound), Rope.charClass(first) == .word, word.count <= 200,
		      first.properties.numericType == nil, isName(word) else { return [] }
		let isVariable = followsDollar(word)
		let found = rope.ranges(of: rope.bytes(in: word), wholeWord: true, limit: Self.maxOccurrences).filter { followsDollar($0) == isVariable }
		guard found.count > 1 else { return [] }
		// Strings and comments are left out here, once, and not at every drawing.
		let names = names(among: found)
		return names.count > 1 ? names : []
	}

	private func followsDollar(_ range: Range<Int>) -> Bool { range.lowerBound > 0 && rope.byte(at: range.lowerBound - 1) == UInt8(ascii: "$") }

	/// Not a word of the language, a string or a comment.
	private func isName(_ range: Range<Int>) -> Bool {
		guard let highlighter else { return false }
		let line = rope.line(containing: range.lowerBound), column = range.lowerBound - rope.offset(ofLine: line)
		highlighter.prepare(upTo: line, in: rope)
		let kind = highlighter.tokens(line: line, in: rope).first { $0.start <= column && column < $0.end }?.kind ?? .plain
		return Self.isName(kind)
	}

	/// Those of the ranges that are names. Every line is read once.
	private func names(among ranges: [Range<Int>]) -> [Range<Int>] {
		guard let highlighter, let last = ranges.last else { return [] }
		highlighter.prepare(upTo: rope.line(containing: last.lowerBound), in: rope)
		var line = -1, start = 0, tokens: [Token] = []
		return ranges.filter { range in
			let own = rope.line(containing: range.lowerBound)
			if own != line { (line, start, tokens) = (own, rope.offset(ofLine: own), highlighter.tokens(line: own, in: rope)) }
			let column = range.lowerBound - start
			let kind = tokens.first { $0.start <= column && column < $0.end }?.kind ?? .plain
			return Self.isName(kind)
		}
	}

	private static func isName(_ kind: TokenKind) -> Bool { ![.keyword, .string, .escape, .number, .comment, .invalid].contains(kind) }

	private func setOccurrences(_ new: [Range<Int>]) {
		guard new != occurrences else { return }
		occurrences = new
		needsDisplay = true
	}

	func drawOccurrences(_ ctx: CGContext, lines: ClosedRange<Int>) {
		guard !occurrences.isEmpty else { return }
		let start = rope.offset(ofLine: lines.lowerBound)
		let end = lines.upperBound + 1 < rope.lineCount ? rope.offset(ofLine: lines.upperBound + 1) : rope.byteCount
		ctx.setFillColor(NSColor.labelColor.withAlphaComponent(highContrast ? 0.22 : 0.1).cgColor)
		for range in occurrences where range.upperBound > start && range.lowerBound < end {
			for rect in rangeRects(range, lines: lines) {
				ctx.addPath(CGPath(roundedRect: rect.insetBy(dx: -1, dy: 1), cornerWidth: 2, cornerHeight: 2, transform: nil))
				ctx.fillPath()
			}
		}
	}
}
