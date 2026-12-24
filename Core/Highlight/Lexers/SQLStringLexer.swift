/// Colors a statement in a string of another language: its keywords, functions, numbers and placeholders.
/// The rest stays the color of the string.
nonisolated enum SQLStringLexer {
	/// `closing` ends the string, `isEscape` tells of a backslash that is one of the language, `interpolation` passes
	/// a variable of it. True when the string ended.
	static func lex(_ s: inout LineScanner, _ tokens: inout [Token], closing: UInt8?, isEscape: (UInt8) -> Bool,
	                interpolation: (inout LineScanner) -> Bool = { _ in false }) -> Bool {
		var segment = s.pos, isClosed = false
		func add(_ from: Int, _ kind: TokenKind, _ s: LineScanner) {
			if from > segment { tokens.append(Token(segment, from - segment, .string)) }
			tokens.append(Token(from, s.pos - from, kind))
			segment = s.pos
		}
		/// The quote of a value or name inside of the statement.
		var quote: UInt8?
		while !s.atEnd {
			let start = s.pos, b = s.peek()
			if let closing, b == closing {
				s.pos += 1
				isClosed = true
				break
			}
			if b == 0x5C, s.pos + 1 < s.count, isEscape(s.peek(1)) {
				if s.peek(1) == closing { quote = quote == nil ? closing : nil }
				s.pos += 2
				add(start, .escape, s)
			} else if interpolation(&s) {
				add(start, .variable, s)
			} else if b == quote {
				quote = nil
				s.pos += 1
			} else if quote != nil {
				s.pos += 1
			} else if b == 0x27 || b == 0x22 || b == 0x60 {
				quote = b
				s.pos += 1
			} else if s.starts(with: "-- ") {
				while !s.atEnd, s.peek() != closing { s.pos += 1 }
				add(start, .comment, s)
			} else if b == 0x3F || b == 0x3A && Bytes.isIdentStart(s.peek(1)) || b == 0x24 && s.peek(1).isASCIIDigit {
				s.pos += 1
				while !s.atEnd, Bytes.isIdent(s.peek()) { s.pos += 1 }
				add(start, .variable, s)
			} else if b == 0x3A, s.peek(1) == b {
				s.pos += 2
			} else if s.scanNumber() {
				add(start, .number, s)
			} else if Bytes.isIdentStart(b) {
				s.skipIdent()
				let word = s.slice(start, s.pos)
				if SQLLexer.constants.contains(word) {
					add(start, .constant, s)
				} else if SQLLexer.keywords.contains(word), word.allSatisfy({ $0 < 0x61 }) || words.contains(word) {
					add(start, .keyword, s)
				} else if s.peek() == 0x28 {
					add(start, .function, s)
				}
			} else {
				s.pos += 1
			}
		}
		if s.pos > segment { tokens.append(Token(segment, s.pos - segment, .string)) }
		return isClosed
	}

	/// Whether a string that starts with the text holds a statement or a piece of one.
	static func isStatement(_ text: ArraySlice<UInt8>) -> Bool { EmbeddedSQL.begins(text) || EmbeddedSQL.continues(text) }

	/// Keywords that are no names of columns, also in lowercase.
	private static let words = WordSet("""
		and as asc between by delete desc distinct from group having in inner insert into is join left like limit not on or
		order select set union update values where
		""", caseInsensitive: true)
}
