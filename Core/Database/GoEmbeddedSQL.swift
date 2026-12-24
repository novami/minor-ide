/// Statements in strings of Go: `"SELECT …"`, a raw string in backquotes and strings joined by `+`.
nonisolated extension EmbeddedSQL {
	static func at(_ offset: Int, inGo source: [UInt8]) -> EmbeddedSQL? {
		all(inGo: source).first { $0.range.lowerBound <= offset && offset <= $0.range.upperBound }
	}

	static func all(inGo source: [UInt8]) -> [EmbeddedSQL] {
		var result: [EmbeddedSQL] = []
		var i = 0
		while let start = nextString(from: i, in: source) {
			let (pieces, end, next) = joined(from: start, in: source)
			i = next
			guard let first = pieces.first, end > first.lowerBound, end - first.lowerBound <= 1 << 17, begins(source[first]) else { continue }
			let range = first.lowerBound..<end
			var sql = [UInt8](repeating: hole, count: range.count), escapes: [Int] = []
			var previous: Range<Int>?
			for piece in pieces {
				for at in piece { sql[at - range.lowerBound] = source[at] }
				if source[piece.lowerBound - 1] != backquote {
					escapes += unescape(&sql, piece.lowerBound - range.lowerBound..<piece.upperBound - range.lowerBound)
				}
				// `"… a = 1 " + "AND …"`: nothing stands between the two.
				if let previous, joins(source[previous.upperBound..<piece.lowerBound]) {
					let isApart = source[previous.upperBound - 1].isASCIISpace || source[piece.lowerBound].isASCIISpace
					for at in previous.upperBound..<piece.lowerBound { sql[at - range.lowerBound] = isApart ? 0x20 : hole }
				}
				previous = piece
			}
			let quote = source[first.lowerBound - 1]
			let found = EmbeddedSQL(range: range, sql: replacingFormats(sql), quote: quote == backquote ? nil : quote, escapes: escapes)
			if found.isStatement { result.append(found) }
		}
		return result
	}

	private static let backquote = UInt8(ascii: "`"), doubleQuote = UInt8(ascii: "\"")

	/// The quote that begins the next string, comments and characters passed.
	private static func nextString(from start: Int, in source: [UInt8]) -> Int? {
		var i = start
		while i < source.count {
			if source[i] == backquote || source[i] == doubleQuote { return i }
			i = passed(i, in: source)
		}
		return nil
	}

	/// After the comment, character or byte at the place.
	private static func passed(_ start: Int, in source: [UInt8]) -> Int {
		let byte = source[start], next = start + 1 < source.count ? source[start + 1] : 0
		var i = start + 1
		if byte == UInt8(ascii: "/"), next == byte {
			while i < source.count, source[i] != 0x0A { i += 1 }
		} else if byte == UInt8(ascii: "/"), next == UInt8(ascii: "*") {
			i += 2
			while i < source.count, !(source[i] == UInt8(ascii: "/") && source[i - 1] == UInt8(ascii: "*")) { i += 1 }
			i += 1
		} else if byte == UInt8(ascii: "'") {
			while i < source.count, source[i] != byte, source[i] != 0x0A { i += source[i] == UInt8(ascii: "\\") ? 2 : 1 }
			i += 1
		}
		return min(i, source.count)
	}

	/// The end of the text in the string whose quote is at `start`. One that is not closed yet ends with its line.
	private static func contentEnd(_ start: Int, in source: [UInt8]) -> Int {
		var i = start + 1
		if source[start] == backquote { return source[i...].firstIndex(of: backquote) ?? source.count }
		while i < source.count, source[i] != doubleQuote, source[i] != 0x0A { i += source[i] == UInt8(ascii: "\\") ? 2 : 1 }
		return min(i, source.count)
	}

	/// The texts of the strings joined by `+` from the one at `start`, the end of the last operand and where to go on.
	private static func joined(from start: Int, in source: [UInt8]) -> (pieces: [Range<Int>], end: Int, next: Int) {
		var pieces: [Range<Int>] = [], end = start, i = start
		while true {
			if i < source.count, source[i] == backquote || source[i] == doubleQuote {
				let close = contentEnd(i, in: source)
				if close > i + 1 { pieces.append(i + 1..<close) }
				end = close
				i = min(close + 1, source.count)
			} else {
				let after = operandEnd(i, in: source)
				guard after > i else { return (pieces, end, max(i, start + 1)) }
				(end, i) = (after, after)
			}
			var next = i
			while next < source.count, source[next].isASCIISpace { next += 1 }
			guard next < source.count, source[next] == UInt8(ascii: "+") else { return (pieces, end, i) }
			next += 1
			while next < source.count {
				if source[next].isASCIISpace { next += 1 } else if source[next] == UInt8(ascii: "/") { next = passed(next, in: source) } else { break }
			}
			i = next
		}
	}

	/// The end of `name`, `t.Name`, `f(x)` or `a[i]`.
	private static func operandEnd(_ start: Int, in source: [UInt8]) -> Int {
		var i = start, depth = 0
		while i < source.count {
			let byte = source[i]
			if byte == UInt8(ascii: "(") || byte == UInt8(ascii: "[") {
				depth += 1
			} else if byte == UInt8(ascii: ")") || byte == UInt8(ascii: "]") {
				if depth == 0 { return i }
				depth -= 1
			} else if depth > 0, byte == backquote || byte == doubleQuote {
				i = contentEnd(i, in: source)
			} else if depth == 0, !byte.isWordByte, byte != UInt8(ascii: ".") {
				return i
			}
			i += 1
		}
		return min(i, source.count)
	}

	/// Whether only quotes, one plus and spaces are there.
	private static func joins(_ text: ArraySlice<UInt8>) -> Bool {
		let rest = text.filter { !$0.isASCIISpace && $0 != backquote && $0 != doubleQuote }
		return rest == [UInt8(ascii: "+")]
	}

	/// `\"` is a quote and `\n` a new line. The backslash becomes a space, so places stay the same. Returns where.
	private static func unescape(_ sql: inout [UInt8], _ range: Range<Int>) -> [Int] {
		let meanings: [UInt8: UInt8] = [
			UInt8(ascii: "\\"): UInt8(ascii: "\\"), doubleQuote: doubleQuote, UInt8(ascii: "n"): 0x0A, UInt8(ascii: "r"): 0x0D, UInt8(ascii: "t"): 0x09,
		]
		var i = range.lowerBound, found: [Int] = []
		while i + 1 < range.upperBound {
			guard sql[i] == UInt8(ascii: "\\") else {
				i += 1
				continue
			}
			if let meaning = meanings[sql[i + 1]] {
				(sql[i], sql[i + 1]) = (0x20, meaning)
				found.append(i)
			}
			i += 2
		}
		return found
	}

	/// `%s`, `%d` and `%[1]v` of `fmt.Sprintf`.
	private static func replacingFormats(_ sql: [UInt8]) -> [UInt8] {
		var result = sql, i = 0
		while i + 1 < sql.count {
			guard sql[i] == UInt8(ascii: "%") else {
				i += 1
				continue
			}
			var end = i + 1
			if sql[end] == UInt8(ascii: "["), let close = sql[end...].prefix(4).firstIndex(of: UInt8(ascii: "]")) { end = close + 1 }
			let isFormat = end < sql.count && "sdvqtxf".utf8.contains(sql[end]) && (end + 1 == sql.count || !sql[end + 1].isWordByte)
			if isFormat { for at in i...end { result[at] = hole } }
			i = max(end, i + 1) + (isFormat ? 1 : 0)
		}
		return result
	}
}
