/// What Extend Selection takes next: the word, the string, what is between brackets, the brackets
/// too, the line, in PHP every expression and statement around, in the end the whole text.
nonisolated public struct StructuralSelection {
	/// Larger PHP files are not parsed for a key press.
	private static let maxParsed = 1 << 20

	private let rope: Rope
	private let language: SyntaxLanguage?
	private let highlighter: SyntaxHighlighter?

	public init(rope: Rope, language: SyntaxLanguage?, highlighter: SyntaxHighlighter?) {
		self.rope = rope
		self.language = language
		self.highlighter = highlighter
	}

	/// The smallest part of the code larger than `range`, which it contains.
	public func larger(than range: Range<Int>) -> Range<Int> {
		var found = [0..<rope.byteCount]
		func offer(_ candidate: Range<Int>) {
			if candidate.lowerBound <= range.lowerBound, candidate.upperBound >= range.upperBound, candidate.count > range.count { found.append(candidate) }
		}
		if range.isEmpty || rope.line(containing: range.lowerBound) == rope.line(containing: range.upperBound) {
			let word = rope.wordRange(at: range.lowerBound)
			if let (first, _) = rope.scalar(at: word.lowerBound), Rope.charClass(first) == .word {
				offer(word)
				if word.lowerBound > 0, rope.byte(at: word.lowerBound - 1) == UInt8(ascii: "$") { offer(word.lowerBound - 1..<word.upperBound) }
			}
			strings(around: range).forEach(offer)
		}
		lines(around: range).forEach(offer)
		brackets(around: range).forEach(offer)
		if language?.name == SyntaxLanguage.php.name, rope.byteCount <= Self.maxParsed { nodes(around: range).forEach(offer) }
		return found.min { $0.count < $1.count } ?? range
	}

	/// The string or comment on the line, without its quotes and with them.
	private func strings(around range: Range<Int>) -> [Range<Int>] {
		guard let highlighter else { return [] }
		let line = rope.line(containing: range.lowerBound), start = rope.offset(ofLine: line)
		highlighter.prepare(upTo: line, in: rope)
		var merged: [(range: Range<Int>, isComment: Bool)] = []
		for token in highlighter.tokens(line: line, in: rope) where [.string, .escape, .comment].contains(token.kind) {
			let one = start + token.start..<start + token.end, isComment = token.kind == .comment
			if let last = merged.last, last.isComment == isComment, last.range.upperBound == one.lowerBound {
				merged[merged.count - 1].range = last.range.lowerBound..<one.upperBound
			} else {
				merged.append((one, isComment))
			}
		}
		return merged.filter { $0.range.lowerBound <= range.lowerBound && $0.range.upperBound >= range.upperBound }.flatMap { found in
			let quotes: Set<UInt8> = [0x22, 0x27, 0x60]
			let first = rope.byte(at: found.range.lowerBound)
			guard !found.isComment, found.range.count > 1, quotes.contains(first), rope.byte(at: found.range.upperBound - 1) == first else { return [found.range] }
			return [found.range.lowerBound + 1..<found.range.upperBound - 1, found.range]
		}
	}

	/// The code of the touched lines, then the lines whole.
	private func lines(around range: Range<Int>) -> [Range<Int>] {
		let first = rope.line(containing: range.lowerBound)
		// A selection of whole lines ends at the start of the next one.
		let atStart = !range.isEmpty && range.upperBound == rope.offset(ofLine: rope.line(containing: range.upperBound))
		let last = max(first, rope.line(containing: range.upperBound) - (atStart ? 1 : 0))
		let whole = rope.offset(ofLine: first)..<(last + 1 < rope.lineCount ? rope.offset(ofLine: last + 1) : rope.byteCount)
		let bytes = rope.bytes(in: whole), blank: Set<UInt8> = [0x20, 0x09, 0x0A]
		guard let start = bytes.firstIndex(where: { !blank.contains($0) }), let end = bytes.lastIndex(where: { !blank.contains($0) }) else { return [whole] }
		return [whole.lowerBound + start..<whole.lowerBound + end + 1, whole]
	}

	private func brackets(around range: Range<Int>) -> [Range<Int>] {
		guard let language, let highlighter else { return [] }
		let matcher = PairMatcher(rope: rope, language: language, highlighter: highlighter)
		var result: [Range<Int>] = []
		var start = range.lowerBound
		// The nearest pair may be the one already selected.
		for _ in 0..<3 {
			guard let pair = matcher.enclosing(start, end: range.upperBound) else { break }
			result.append(pair.open + 1..<pair.close)
			// The code inside braces on lines of their own, without the breaks around it.
			let bytes = rope.bytes(in: pair.open + 1..<pair.close), blank: Set<UInt8> = [0x20, 0x09, 0x0A]
			if let first = bytes.firstIndex(where: { !blank.contains($0) }), let last = bytes.lastIndex(where: { !blank.contains($0) }) {
				result.append(pair.open + 1 + first..<pair.open + 2 + last)
			}
			result.append(pair.open..<pair.close + 1)
			start = pair.open
		}
		return result
	}

	/// Every node of the syntax tree around the range.
	private func nodes(around range: Range<Int>) -> [Range<Int>] {
		let tree = PHPParser.parse(rope.bytes(in: 0..<rope.byteCount))
		var result: [Range<Int>] = []
		var stack = tree.children(of: 0)
		while let node = stack.popLast() {
			let first = Int(tree.nodes[node].firstToken), last = Int(tree.nodes[node].endToken) - 1
			guard first <= last else { continue }
			let bytes = Int(tree.tokens[first].start)..<Int(tree.tokens[last].end)
			guard bytes.lowerBound <= range.lowerBound, bytes.upperBound >= range.upperBound else { continue }
			result.append(bytes)
			stack = tree.children(of: node)
		}
		return result
	}
}
