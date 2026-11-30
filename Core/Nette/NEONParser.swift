/// Syntax check of NEON as nette/neon 3 reads it. Only the first error is reported:
/// after it the indentation no longer says where a block ends.
nonisolated public struct NEONError: Error, Equatable {
	public enum Code: Sendable, Equatable {
		case unexpected, unterminatedString, invalidEscape, badIndentation, mixedIndentation, unacceptableKey, tooDeep
		case duplicateKey(String)
	}

	public let code: Code
	/// Byte range in the checked source; empty at the end of the file.
	public let range: Range<Int>
}

nonisolated public enum NEONParser {
	public static func firstError(in source: [UInt8]) -> NEONError? {
		do {
			var tokens: [Token] = []
			try Lexer(source: source).lex(into: &tokens)
			var parser = Parser(source: source, tokens: tokens)
			try parser.parse()
			return nil
		} catch {
			return error
		}
	}

	/// The tokens up to the first one that cannot be read.
	static func tokens(of source: [UInt8]) -> [Token] {
		var tokens: [Token] = []
		try? Lexer(source: source).lex(into: &tokens)
		return tokens
	}

	struct Token {
		enum Kind: Equatable {
			case string, literal, newline
			case char(UInt8)
		}

		let kind: Kind
		let range: Range<Int>
		/// The whitespace before the first token of a line.
		var indent: Range<Int>?
	}

	private struct Lexer {
		let source: [UInt8]

		func lex(into tokens: inout [Token]) throws(NEONError) {
			var i = source.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
			var lineStart = true
			var indent = i..<i
			func add(_ kind: Token.Kind, _ range: Range<Int>) {
				tokens.append(Token(kind: kind, range: range, indent: lineStart && kind != .newline ? indent : nil))
				lineStart = kind == .newline
				if lineStart { indent = range.upperBound..<range.upperBound }
			}
			while i < source.count {
				let start = i
				switch source[i] {
				case UInt8(ascii: "\n"):
					i += 1
					add(.newline, start..<i)
				case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\r"):
					while i < source.count && isBlank(source[i]) { i += 1 }
					if lineStart { indent = start..<i }
				case UInt8(ascii: "#"):
					while i < source.count && source[i] != UInt8(ascii: "\n") { i += 1 }
				case UInt8(ascii: "\""), UInt8(ascii: "'"):
					i = try string(at: i)
					add(.string, start..<i)
				default:
					if let end = literal(at: i) {
						i = end
						add(.literal, start..<i)
					} else if ",:=[]{}()-".utf8.contains(source[i]) {
						i += 1
						add(.char(source[start]), start..<i)
					} else {
						throw NEONError(code: .unexpected, range: start..<start + 1)
					}
				}
			}
		}

		private func isBlank(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 || b == 0x0D }

		private func byte(_ i: Int) -> UInt8 { i < source.count ? source[i] : 0x0A }

		/// The end of the string starting at `start`.
		private func string(at start: Int) throws(NEONError) -> Int {
			let quote = source[start]
			if byte(start + 1) == quote && byte(start + 2) == quote {
				var i = start + 3
				if byte(i) == 0x0D { i += 1 }
				if i < source.count && source[i] == 0x0A, let end = multilineEnd(after: i, quote: quote) {
					if quote == UInt8(ascii: "\"") { try checkEscapes(i..<end - 3) }
					return end
				}
				if i >= source.count || source[i] == 0x0A { throw NEONError(code: .unterminatedString, range: start..<start + 3) }
			}
			var i = start + 1
			while i < source.count && source[i] != 0x0A {
				if source[i] == quote {
					// '' stands for a quote inside single quotes.
					if quote == UInt8(ascii: "'") && byte(i + 1) == quote {
						i += 2
						continue
					}
					if quote == UInt8(ascii: "\"") { try checkEscapes(start + 1..<i) }
					return i + 1
				}
				i += quote == UInt8(ascii: "\"") && source[i] == UInt8(ascii: "\\") && byte(i + 1) != 0x0A ? 2 : 1
			}
			throw NEONError(code: .unterminatedString, range: start..<min(i, source.count))
		}

		/// A multi-line string ends on a line starting with the closing quotes.
		private func multilineEnd(after newline: Int, quote: UInt8) -> Int? {
			var i = newline
			while i < source.count {
				i += 1
				while i < source.count && isBlank(source[i]) { i += 1 }
				if byte(i) == quote && byte(i + 1) == quote && byte(i + 2) == quote { return i + 3 }
				while i < source.count && source[i] != 0x0A { i += 1 }
			}
			return nil
		}

		private func checkEscapes(_ range: Range<Int>) throws(NEONError) {
			var i = range.lowerBound
			while i < range.upperBound {
				guard source[i] == UInt8(ascii: "\\") else {
					i += 1
					continue
				}
				let next = byte(i + 1)
				let digits = next == UInt8(ascii: "u") ? 4 : next == UInt8(ascii: "x") ? 2 : 0
				let valid = digits > 0
					? (i + 2..<i + 2 + digits).allSatisfy { $0 < range.upperBound && Character(UnicodeScalar(source[$0])).isHexDigit }
					: "tnrfb\"\\/_".utf8.contains(next)
				guard valid else { throw NEONError(code: .invalidEscape, range: i..<min(i + 2, range.upperBound)) }
				i += 2 + digits
			}
		}

		/// The end of the unquoted literal starting at `start`, if one does.
		private func literal(at start: Int) -> Int? {
			let first = source[start]
			if first == UInt8(ascii: ":") || first == UInt8(ascii: "-") {
				let quoted = start > 0 && (source[start - 1] == UInt8(ascii: "\"") || source[start - 1] == UInt8(ascii: "'"))
				guard !quoted, !"\"',=[]{}()\n\t \r".utf8.contains(byte(start + 1)) else { return nil }
			} else if "#\"',=[]{}()`".utf8.contains(first) {
				return nil
			}
			var i = start + (first == UInt8(ascii: ":") || first == UInt8(ascii: "-") ? 2 : 1)
			while i < source.count {
				let b = source[i]
				if b == UInt8(ascii: ":") {
					if "\n\t \r,]})".utf8.contains(byte(i + 1)) { break }
					i += 1
				} else if isBlank(b) {
					var next = i
					while next < source.count && isBlank(source[next]) { next += 1 }
					if "#,:=]})(\n".utf8.contains(byte(next)) { break }
					i = next + 1
				} else if ",=]})(\n".utf8.contains(b) {
					break
				} else {
					i += 1
				}
			}
			return i
		}
	}

	private struct Parser {
		static let maxDepth = 200

		let source: [UInt8]
		let tokens: [Token]
		var position = 0
		var depth = 0

		/// A parsed value: its text when it may be a key.
		private struct Value {
			let key: String?
			let range: Range<Int>
		}

		mutating func parse() throws(NEONError) {
			skipNewlines()
			try block(indent: indentation)
			skipNewlines()
			if position < tokens.count { throw error(.unexpected) }
		}

		private mutating func block(indent: [UInt8], onlyBullets: Bool = false) throws(NEONError) {
			try enter()
			defer { depth -= 1 }
			var keys: Set<String> = []
			var hasItems = false
			while true {
				var hasKey = false
				if !consume("-") {
					if position >= tokens.count || onlyBullets { return }
					let value = try value()
					guard consume(":") || consume("=") else {
						// A block without keys is the single value.
						if hasItems { throw error(.unexpected) }
						return
					}
					try check(value, in: &keys)
					hasKey = true
				}
				hasItems = true
				if consumeNewline() {
					skipNewlines()
					let next = indentation
					let order = try compare(next, indent)
					if order > 0 {
						try block(indent: next)
					} else if order < 0 {
						return
					} else if hasKey && isNext("-") {
						try block(indent: indent, onlyBullets: true)
					}
				} else if !hasKey {
					try block(indent: bulletIndent(indent))
				} else if position < tokens.count {
					_ = try value()
				}
				// A nested block has already stopped at the start of a line.
				if position < tokens.count && !consumeNewline() && tokens[position].indent == nil { throw error(.unexpected) }
				skipNewlines()
				let order = try compare(indentation, indent)
				if order > 0 { throw error(.badIndentation) }
				if order < 0 { return }
			}
		}

		/// The indentation of the further lines of a block opened after "- ": a tab more
		/// than the bullet's, otherwise two spaces more.
		private func bulletIndent(_ indent: [UInt8]) -> [UInt8] {
			let tabbed = indent + [UInt8(ascii: "\t")]
			var open = 0
			for token in tokens[position...] {
				if open <= 0, let range = token.indent, token.range != tokens[position].range {
					if source[range].starts(with: tabbed) { return tabbed }
					break
				}
				if case .char(let c) = token.kind {
					if "[({".utf8.contains(c) { open += 1 }
					if "])}".utf8.contains(c) { open -= 1 }
				}
			}
			return indent + Array("  ".utf8)
		}

		private mutating func value() throws(NEONError) -> Value {
			guard position < tokens.count else { throw error(.unexpected) }
			let token = tokens[position]
			var value: Value
			switch token.kind {
			case .string, .literal:
				position += 1
				let text = token.kind == .string ? source[token.range].dropFirst().dropLast() : source[token.range]
				value = Value(key: String(decoding: text, as: UTF8.self), range: token.range)
			case .char(let c) where "[({".utf8.contains(c):
				try braces()
				value = Value(key: nil, range: token.range)
			default:
				throw error(.unexpected)
			}
			// An entity, possibly a chain: Name(…)Other(…).
			guard isNext("(") else { return value }
			try braces()
			while position < tokens.count, tokens[position].kind == .literal {
				position += 1
				if isNext("(") { try braces() }
			}
			return Value(key: nil, range: value.range)
		}

		private mutating func braces() throws(NEONError) {
			try enter()
			defer { depth -= 1 }
			let end: Character = consume("{") ? "}" : consume("[") ? "]" : ")"
			if end == ")" { _ = consume("(") }
			var keys: Set<String> = []
			while true {
				skipNewlines()
				if consume(end) { return }
				let item = try value()
				if consume(":") || consume("=") {
					try check(item, in: &keys)
					if !isNextNewline && !isNext(",") && !isNext(end) { _ = try value() }
				}
				if consume(",") || consumeNewline() { continue }
				if !consume(end) { throw error(.unexpected) }
				return
			}
		}

		private func check(_ value: Value, in keys: inout Set<String>) throws(NEONError) {
			guard let key = value.key else { throw NEONError(code: .unacceptableKey, range: value.range) }
			guard keys.insert(key).inserted else { throw NEONError(code: .duplicateKey(key), range: value.range) }
		}

		private mutating func enter() throws(NEONError) {
			depth += 1
			if depth > Self.maxDepth { throw error(.tooDeep) }
		}

		/// The whitespace of the line when the current token starts it.
		private var indentation: [UInt8] {
			guard position < tokens.count, let indent = tokens[position].indent else { return [] }
			return Array(source[indent])
		}

		private func compare(_ a: [UInt8], _ b: [UInt8]) throws(NEONError) -> Int {
			guard zip(a, b).allSatisfy(==) else { throw error(.mixedIndentation) }
			return a.count - b.count
		}

		private var isNextNewline: Bool { position < tokens.count && tokens[position].kind == .newline }

		private func isNext(_ c: Character) -> Bool {
			position < tokens.count && tokens[position].kind == .char(c.asciiValue ?? 0)
		}

		private mutating func consume(_ c: Character) -> Bool {
			guard isNext(c) else { return false }
			position += 1
			return true
		}

		private mutating func consumeNewline() -> Bool {
			guard isNextNewline else { return false }
			position += 1
			return true
		}

		private mutating func skipNewlines() {
			while consumeNewline() {}
		}

		private func error(_ code: NEONError.Code) -> NEONError {
			NEONError(code: code, range: position < tokens.count ? tokens[position].range : source.count..<source.count)
		}
	}
}
