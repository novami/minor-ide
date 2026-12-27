/// Finds the counterpart of the bracket or quote next to a caret. Tokens tell code from strings
/// and comments, so a bracket in a text never pairs with one in the code.
nonisolated public struct PairMatcher {
	private let rope: Rope
	private let language: SyntaxLanguage
	private let highlighter: SyntaxHighlighter
	/// How far a counterpart is looked for, in lines each way.
	private static let maxLines = 20_000
	/// Longer lines (minified files) are not lexed with every move of the caret.
	private static let maxLineLength = 20_000

	public init(rope: Rope, language: SyntaxLanguage, highlighter: SyntaxHighlighter) {
		self.rope = rope
		self.language = language
		self.highlighter = highlighter
	}

	/// Offsets of the pair in the order of the text. What the caret is right outside of wins:
	/// an opening character after it, then a closing one before it.
	public func pair(at caret: Int) -> (open: Int, close: Int)? {
		let line = rope.line(containing: caret)
		let range = rope.lineRange(line)
		guard range.count <= Self.maxLineLength else { return nil }
		let after = caret < range.upperBound ? match(caret - range.lowerBound, line: line) : nil
		if let after, after.open == caret { return after }
		let before = caret > range.lowerBound ? match(caret - range.lowerBound - 1, line: line) : nil
		if let before, before.close == caret - 1 { return before }
		return after ?? before
	}

	/// The nearest brackets with `start..<end` between them.
	public func enclosing(_ start: Int, end: Int) -> (open: Int, close: Int)? {
		let first = rope.line(containing: start)
		var depths = [Int](repeating: 0, count: language.brackets.count)
		for line in stride(from: first, through: max(0, first - Self.maxLines), by: -1) {
			let base = rope.offset(ofLine: line)
			let found = language.brackets.indices.flatMap { kind in columns(of: language.brackets[kind], line: line).map { (kind: kind, column: $0.column, opens: $0.opens) } }
			for item in found.sorted(by: { $0.column > $1.column }) where base + item.column < start {
				depths[item.kind] += item.opens ? -1 : 1
				guard depths[item.kind] < 0 else { continue }
				depths[item.kind] = 0
				if let pair = matchBracket(item.column, line: line, language.brackets[item.kind], forward: true), pair.close >= end { return pair }
			}
		}
		return nil
	}

	private func match(_ column: Int, line: Int) -> (open: Int, close: Int)? {
		let bytes = rope.bytes(in: rope.lineRange(line))
		guard column < bytes.count else { return nil }
		let byte = bytes[column]
		if language.quotes.contains(byte) { return matchQuote(column, line: line) }
		guard let bracket = language.brackets.first(where: { $0.open == byte || $0.close == byte }) else { return nil }
		return matchBracket(column, line: line, bracket, forward: byte == bracket.open)
	}

	// MARK: Brackets

	/// Columns of the bracket in the code of a line.
	private func columns(of bracket: (open: UInt8, close: UInt8), line: Int) -> [(column: Int, opens: Bool)] {
		let bytes = rope.bytes(in: rope.lineRange(line))
		guard bytes.count <= Self.maxLineLength else { return [] }
		var found: [(column: Int, opens: Bool)] = []
		for (i, b) in bytes.enumerated() where b == bracket.open || b == bracket.close { found.append((i, b == bracket.open)) }
		guard !found.isEmpty else { return [] }
		highlighter.prepare(upTo: line, in: rope)
		let texts = highlighter.tokens(line: line, bytes: bytes).filter { $0.kind == .string || $0.kind == .comment || $0.kind == .escape }
		return found.filter { f in !texts.contains { $0.start <= f.column && f.column < $0.end } }
	}

	private func matchBracket(_ column: Int, line: Int, _ bracket: (open: UInt8, close: UInt8), forward: Bool) -> (open: Int, close: Int)? {
		let own = columns(of: bracket, line: line)
		guard let index = own.firstIndex(where: { $0.column == column }) else { return nil }
		let start = rope.offset(ofLine: line) + column
		var depth = 0
		func scan(_ line: Int, _ list: some Sequence<(column: Int, opens: Bool)>) -> Int? {
			for item in list {
				depth += item.opens == forward ? 1 : -1
				if depth == 0 { return rope.offset(ofLine: line) + item.column }
			}
			return nil
		}
		if forward {
			if let end = scan(line, own[index...]) { return (start, end) }
			for l in (line + 1)..<max(line + 1, min(rope.lineCount, line + Self.maxLines)) {
				if let end = scan(l, columns(of: bracket, line: l)) { return (start, end) }
			}
		} else {
			if let end = scan(line, own[...index].reversed()) { return (end, start) }
			for l in stride(from: line - 1, through: max(0, line - Self.maxLines), by: -1) {
				if let end = scan(l, columns(of: bracket, line: l).reversed()) { return (end, start) }
			}
		}
		return nil
	}

	// MARK: Quotes

	private struct Quotes {
		var pairs: [(open: Int, close: Int)] = []
		/// Closes a string of an earlier line.
		var closing: Int?
		/// Opens a string that goes on below.
		var opening: Int?
		/// `${ }` of a template goes over the end or start of the line, so the lines next to it are in another string.
		var crosses = false
	}

	/// The strings of a line that begins inside of `start`.
	private func quotes(line: Int, start: OpenString?) -> Quotes {
		var result = Quotes()
		let bytes = rope.bytes(in: rope.lineRange(line))
		guard bytes.count <= Self.maxLineLength else { return result }
		if start == .raw, line + 1 < rope.lineCount, stringOpen(atLine: line + 1) == .raw { return result }
		var open: (quote: UInt8, column: Int?)?
		if case .quoted(let quote) = start { open = (quote, nil) }
		/// The strings around the code in `${ }` or in a tag of Latte.
		var around: [(quote: UInt8, column: Int?)?] = []
		let hasTemplates = language.quotes.contains(0x60)
		highlighter.prepare(upTo: line, in: rope)
		for token in highlighter.tokens(line: line, bytes: bytes) where token.end <= bytes.count && token.length > 0 {
			if token.kind == .macro {
				let text = bytes[token.start..<token.end]
				if text.elementsEqual("${".utf8) || text.first == 0x7B && !text.starts(with: "{{".utf8) {
					around.append(open)
					open = nil
				} else if text.elementsEqual("}".utf8) {
					if let last = around.popLast() {
						open = last
					} else if hasTemplates {
						open = (0x60, nil)
						result.crosses = true
					}
				}
			}
			// The quotes of n:attributes are tokens of their own.
			guard token.kind == .string || token.kind == .macro && token.length == 1 else { continue }
			// A whole string in one token, also inside another one ({$x|date:"Y"} in an attribute).
			if token.length > 1, language.quotes.contains(bytes[token.start]), bytes[token.end - 1] == bytes[token.start] {
				result.pairs.append((token.start, token.end - 1))
				continue
			}
			for column in token.start..<token.end where language.quotes.contains(bytes[column]) {
				if let current = open {
					guard current.quote == bytes[column] else { continue }
					if let from = current.column { result.pairs.append((from, column)) } else if !result.crosses, result.closing == nil { result.closing = column }
					open = nil
				} else {
					open = (bytes[column], column)
				}
			}
		}
		result.opening = open?.column
		if hasTemplates, !around.isEmpty { result.crosses = true }
		return result
	}

	private func stringOpen(atLine line: Int) -> OpenString? {
		highlighter.lexer.openString(at: highlighter.state(atLine: line, in: rope))
	}

	private func matchQuote(_ column: Int, line: Int) -> (open: Int, close: Int)? {
		let own = quotes(line: line, start: stringOpen(atLine: line))
		let base = rope.offset(ofLine: line)
		if let pair = own.pairs.first(where: { $0.open == column || $0.close == column }) { return (base + pair.open, base + pair.close) }
		if own.opening == column {
			for l in (line + 1)..<max(line + 1, min(rope.lineCount, line + Self.maxLines)) {
				guard case .quoted = stringOpen(atLine: l) else { return nil }
				let found = quotes(line: l, start: stringOpen(atLine: l))
				if let end = found.closing { return (base + column, rope.offset(ofLine: l) + end) }
				if found.crosses { return nil }
			}
		} else if own.closing == column {
			for l in stride(from: line - 1, through: max(0, line - Self.maxLines), by: -1) {
				let found = quotes(line: l, start: stringOpen(atLine: l))
				if let start = found.opening { return (rope.offset(ofLine: l) + start, base + column) }
				guard !found.crosses, case .quoted = stringOpen(atLine: l) else { return nil }
			}
		}
		return nil
	}
}
