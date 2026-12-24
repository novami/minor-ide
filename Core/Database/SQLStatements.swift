import Foundation
import SQLite3

/// The statements of an SQL text, to run the one at the cursor. Ranges are UTF-8 offsets.
nonisolated public enum SQLStatements {
	public enum Dialect: Sendable { case sqlite, mysql, postgresql, redis }

	/// The longest `DELIMITER` taken from a script.
	static let maxDelimiter = 16

	/// Split at semicolons that end a statement: not those in strings, comments or the body
	/// of a trigger (the SQLite tokenizer decides). Parts without SQL are left out.
	public static func ranges(in sql: String, dialect: Dialect = .sqlite) -> [Range<Int>] {
		if dialect == .mysql { return mysqlStatements(Array(sql.utf8)).map(\.range) }
		if dialect == .postgresql { return postgresStatements(Array(sql.utf8)) }
		if dialect == .redis { return RedisCommand.ranges(in: sql) }
		let bytes = Array(sql.utf8)
		var ranges: [Range<Int>] = []
		var start = 0
		// Semicolons in strings and comments are skipped here, so the tokenizer, which reads the
		// whole statement each time, runs only where one may end. A budget keeps a trigger body
		// full of semicolons from making that quadratic.
		var quote: UInt8?, lineComment = false, blockComment = false
		var budget = 16 << 20
		var i = 0
		while i < bytes.count {
			let byte = bytes[i], next = i + 1 < bytes.count ? bytes[i + 1] : 0
			if let open = quote {
				if byte == (open == UInt8(ascii: "[") ? UInt8(ascii: "]") : open) { quote = nil }
			} else if lineComment {
				if byte == 10 { lineComment = false }
			} else if blockComment {
				if byte == UInt8(ascii: "*") && next == UInt8(ascii: "/") {
					blockComment = false
					i += 1
				}
			} else if byte == UInt8(ascii: "-") && next == UInt8(ascii: "-") {
				lineComment = true
			} else if byte == UInt8(ascii: "/") && next == UInt8(ascii: "*") {
				blockComment = true
				i += 1
			} else if [UInt8(ascii: "'"), UInt8(ascii: "\""), UInt8(ascii: "`"), UInt8(ascii: "[")].contains(byte) {
				quote = byte
			} else if byte == UInt8(ascii: ";") {
				budget -= i + 1 - start
				if budget < 0 || sqlite3_complete(String(decoding: bytes[start...i], as: UTF8.self)) != 0 {
					if !isBlank(bytes[start...i]) { ranges.append(start..<i + 1) }
					start = i + 1
				}
			}
			i += 1
		}
		if !isBlank(bytes[start...]) { ranges.append(start..<bytes.count) }
		return ranges
	}

	/// The statement the cursor is in, or the one it follows on the same line.
	public static func statement(in sql: String, at offset: Int, dialect: Dialect = .sqlite) -> String? {
		let bytes = Array(sql.utf8)
		let all = ranges(in: sql, dialect: dialect)
		var found = all.first { offset <= $0.upperBound } ?? all.last
		if let previous = all.last(where: { $0.upperBound <= offset }), offset <= bytes.count,
		   bytes[previous.upperBound..<offset].allSatisfy({ $0 == 32 || $0 == 9 }) {
			found = previous
		}
		guard let found else { return nil }
		let text = String(decoding: bytes[found], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
		// A statement ending with another delimiter has to keep it for the next split.
		if dialect == .mysql, let part = mysqlStatements(bytes).first(where: { $0.range == found }), part.delimiter != ";" {
			return "DELIMITER \(part.delimiter)\n" + text
		}
		return text
	}

	/// The statements of an SQL text as a MySQL server takes them: one at a time, without the
	/// delimiter and its `DELIMITER` lines.
	public static func mysqlTexts(in sql: String) -> [String] {
		let bytes = Array(sql.utf8)
		return mysqlStatements(bytes).map {
			String(decoding: bytes[$0.body], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
		}
	}

	/// The statements of an SQL text as a PostgreSQL server takes them: one at a time.
	public static func postgresTexts(in sql: String) -> [String] {
		let bytes = Array(sql.utf8)
		return postgresStatements(bytes).map {
			String(decoding: bytes[$0], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
		}
	}

	/// The first word of a statement after comments, in lowercase.
	public static func keyword(of statement: String) -> String {
		let bytes = Array(statement.utf8)
		var i = 0
		while i < bytes.count {
			if let end = comment(bytes, i) {
				i = end
			} else if bytes[i] <= 32 || bytes[i] == UInt8(ascii: "(") {
				i += 1
			} else {
				break
			}
		}
		return String(decoding: bytes[i...].prefix { UnicodeScalar($0).properties.isAlphabetic }, as: UTF8.self).lowercased()
	}

	private struct Part {
		/// With the delimiter, and without it.
		let range: Range<Int>
		let body: Range<Int>
		let delimiter: String
	}

	/// The end of a comment starting at `i`. `/*!` and `/*M!` hold SQL the server runs.
	private static func comment(_ bytes: [UInt8], _ i: Int) -> Int? {
		func at(_ offset: Int) -> UInt8 { i + offset < bytes.count ? bytes[i + offset] : 0 }
		let hash = bytes[i] == UInt8(ascii: "#")
		let dashes = bytes[i] == UInt8(ascii: "-") && at(1) == UInt8(ascii: "-") && at(2) <= 32
		if hash || dashes { return bytes[i...].firstIndex(of: 10) ?? bytes.count }
		guard bytes[i] == UInt8(ascii: "/"), at(1) == UInt8(ascii: "*"), at(2) != UInt8(ascii: "!"),
		      !(at(2) == UInt8(ascii: "M") && at(3) == UInt8(ascii: "!")) else { return nil }
		var j = i + 2
		while j + 1 < bytes.count {
			if bytes[j] == UInt8(ascii: "*") && bytes[j + 1] == UInt8(ascii: "/") { return j + 2 }
			j += 1
		}
		return bytes.count
	}

	private static func mysqlStatements(_ bytes: [UInt8]) -> [Part] {
		var parts: [Part] = []
		var delimiter = Array(";".utf8)
		var start = 0
		var hasSQL = false
		var i = 0
		func end(_ body: Int, _ upper: Int) {
			if hasSQL {
				parts.append(Part(range: start..<upper, body: start..<body, delimiter: String(decoding: delimiter, as: UTF8.self)))
			}
			start = upper
			hasSQL = false
		}
		while i < bytes.count {
			let byte = bytes[i]
			if let next = comment(bytes, i) {
				i = next
			} else if byte <= 32 {
				i += 1
			} else if !hasSQL, i + 9 < bytes.count, bytes[i + 9] == 32 || bytes[i + 9] == 9,
			          String(decoding: bytes[i..<i + 9], as: UTF8.self).uppercased() == "DELIMITER" {
				// A command of the client: the rest of the line ends the statements from here on.
				let line = bytes[i...].firstIndex(of: 10) ?? bytes.count
				let word = bytes[(i + 9)..<line].split { $0 <= 32 }.first
				// A real delimiter is short, a long one would make every byte a long comparison.
				if let word, word.count <= Self.maxDelimiter { delimiter = Array(word) }
				i = line
				start = line
			} else if bytes[i...].starts(with: delimiter) {
				end(i, i + delimiter.count)
				i += delimiter.count
			} else if byte == UInt8(ascii: "'") || byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "`") {
				hasSQL = true
				i += 1
				while i < bytes.count && bytes[i] != byte {
					i += bytes[i] == UInt8(ascii: "\\") && byte != UInt8(ascii: "`") ? 2 : 1
				}
				i += 1
			} else {
				hasSQL = true
				i += 1
			}
		}
		end(bytes.count, bytes.count)
		return parts
	}

	/// Semicolons end a statement outside strings, quoted names, comments, parentheses and the
	/// `BEGIN ATOMIC … END` body of a routine.
	private static func postgresStatements(_ bytes: [UInt8]) -> [Range<Int>] {
		var ranges: [Range<Int>] = []
		var start = 0
		var hasSQL = false
		var words: [String] = []
		var parentheses = 0
		var blocks = 0
		var i = 0
		func at(_ index: Int) -> UInt8 { index < bytes.count ? bytes[index] : 0 }
		func isWord(_ byte: UInt8) -> Bool {
			byte >= 0x80 || byte == UInt8(ascii: "_") || UnicodeScalar(byte).properties.isAlphabetic
				|| (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
		}
		/// Past the closing quote, a doubled quote reads as two strings.
		func quoted(_ from: Int, _ quote: UInt8, escapes: Bool) -> Int {
			var j = from + 1
			while j < bytes.count && bytes[j] != quote { j += escapes && bytes[j] == UInt8(ascii: "\\") ? 2 : 1 }
			return min(j + 1, bytes.count)
		}
		while i < bytes.count {
			let byte = bytes[i]
			if byte == UInt8(ascii: "-") && at(i + 1) == UInt8(ascii: "-") {
				i = bytes[i...].firstIndex(of: 10) ?? bytes.count
			} else if byte == UInt8(ascii: "/") && at(i + 1) == UInt8(ascii: "*") {
				// Block comments nest.
				var depth = 0
				repeat {
					if at(i) == UInt8(ascii: "/") && at(i + 1) == UInt8(ascii: "*") {
						depth += 1
						i += 2
					} else if at(i) == UInt8(ascii: "*") && at(i + 1) == UInt8(ascii: "/") {
						depth -= 1
						i += 2
					} else {
						i += 1
					}
				} while depth > 0 && i < bytes.count
			} else if byte <= 32 {
				i += 1
			} else if byte == UInt8(ascii: ";") && parentheses == 0 && blocks == 0 {
				i += 1
				if hasSQL { ranges.append(start..<i) }
				start = i
				hasSQL = false
				words = []
			} else {
				hasSQL = true
				if byte == UInt8(ascii: "'") || byte == UInt8(ascii: "\"") {
					i = quoted(i, byte, escapes: false)
				} else if byte | 0x20 == UInt8(ascii: "e") && at(i + 1) == UInt8(ascii: "'") {
					i = quoted(i + 1, UInt8(ascii: "'"), escapes: true)
				} else if byte == UInt8(ascii: "$") {
					var j = i + 1
					while j < bytes.count && isWord(bytes[j]) { j += 1 }
					let isTag = at(j) == UInt8(ascii: "$") && !(UInt8(ascii: "0")...UInt8(ascii: "9")).contains(at(i + 1))
					guard isTag else {
						i += 1
						continue
					}
					let tag = bytes[i...j]
					i = j + 1
					while i < bytes.count && !bytes[i...].starts(with: tag) { i += 1 }
					i = min(i + tag.count, bytes.count)
				} else if isWord(byte) {
					var j = i + 1
					while j < bytes.count && (isWord(bytes[j]) || bytes[j] == UInt8(ascii: "$")) { j += 1 }
					let word = String(decoding: bytes[i..<j], as: UTF8.self).lowercased()
					i = j
					if words.count < 4 { words.append(word) }
					guard words.first == "create", words.contains(where: { $0 == "function" || $0 == "procedure" }) else { continue }
					if word == "begin" || (word == "case" && blocks > 0) {
						blocks += 1
					} else if word == "end" && blocks > 0 {
						blocks -= 1
					}
				} else {
					if byte == UInt8(ascii: "(") { parentheses += 1 }
					if byte == UInt8(ascii: ")") && parentheses > 0 { parentheses -= 1 }
					i += 1
				}
			}
		}
		if hasSQL { ranges.append(start..<bytes.count) }
		return ranges
	}

	/// Only whitespace, semicolons and comments.
	private static func isBlank(_ bytes: ArraySlice<UInt8>) -> Bool {
		var i = bytes.startIndex
		func next(_ c: Character) -> Bool { i + 1 < bytes.endIndex && bytes[i + 1] == c.asciiValue }
		while i < bytes.endIndex {
			switch bytes[i] {
			case 9, 10, 12, 13, 32, UInt8(ascii: ";"): i += 1
			case UInt8(ascii: "-") where next("-"):
				while i < bytes.endIndex && bytes[i] != 10 { i += 1 }
			case UInt8(ascii: "/") where next("*"):
				i += 2
				while i < bytes.endIndex && !(bytes[i] == UInt8(ascii: "*") && next("/")) { i += 1 }
				i = min(i + 2, bytes.endIndex)
			default: return false
			}
		}
		return true
	}
}
