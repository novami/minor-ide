import Foundation
import SQLite3

/// The statements of an SQL text, to run the one at the cursor. Ranges are UTF-8 offsets.
nonisolated public enum SQLStatements {
	/// Split at semicolons that end a statement: not those in strings, comments or the body
	/// of a trigger (the SQLite tokenizer decides). Parts without SQL are left out.
	public static func ranges(in sql: String) -> [Range<Int>] {
		let bytes = Array(sql.utf8)
		var ranges: [Range<Int>] = []
		var start = 0
		for i in bytes.indices where bytes[i] == UInt8(ascii: ";") {
			let part = String(decoding: bytes[start...i], as: UTF8.self)
			guard sqlite3_complete(part) != 0 else { continue }
			if !isBlank(bytes[start...i]) { ranges.append(start..<i + 1) }
			start = i + 1
		}
		if !isBlank(bytes[start...]) { ranges.append(start..<bytes.count) }
		return ranges
	}

	/// The statement the cursor is in, or the one it follows on the same line.
	public static func statement(in sql: String, at offset: Int) -> String? {
		let bytes = Array(sql.utf8)
		let all = ranges(in: sql)
		var found = all.first { offset <= $0.upperBound } ?? all.last
		if let previous = all.last(where: { $0.upperBound <= offset }), offset <= bytes.count,
		   bytes[previous.upperBound..<offset].allSatisfy({ $0 == 32 || $0 == 9 }) {
			found = previous
		}
		return found.map { String(decoding: bytes[$0], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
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
