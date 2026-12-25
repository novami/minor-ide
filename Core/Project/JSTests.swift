/// The tests that a JavaScript or TypeScript file declares by `describe()`, `it()` and `test()`, read without running it.
nonisolated enum JSTests {
	private static let suites: Set<String> = ["describe", "suite"], tests: Set<String> = ["it", "test"]

	static func isTestFile(_ name: String) -> Bool { name.wholeMatch(of: #/.+\.(test|spec)\.[cm]?[jt]sx?/#) != nil }

	static func points(in source: [UInt8]) -> [TestPoint] {
		let code = masked(source)
		var points: [TestPoint] = []
		/// The names around, with the depth of brackets in which they hold.
		var open: [(depth: Int, pattern: String)] = []
		var depth = 0, line = 0, i = 0
		func skipSpaces(_ at: Int) -> Int {
			var at = at
			while at < code.count, code[at].isASCIISpace { at += 1 }
			return at
		}
		/// The end of the bracket opened at the place.
		func end(of start: Int) -> Int {
			var level = 0, at = start
			while at < code.count {
				if code[at] == UInt8(ascii: "(") { level += 1 }
				if code[at] == UInt8(ascii: ")") { level -= 1 }
				at += 1
				if level == 0 { break }
			}
			return at
		}
		while i < code.count {
			let byte = code[i]
			switch byte {
			case UInt8(ascii: "\n"): line += 1
			case UInt8(ascii: "("): depth += 1
			case UInt8(ascii: ")"):
				depth -= 1
				while let last = open.last, last.depth > depth { open.removeLast() }
			default: break
			}
			guard isName(byte), i == 0 || !isName(code[i - 1]) && code[i - 1] != UInt8(ascii: ".") else {
				i += 1
				continue
			}
			var at = i
			while at < code.count, isName(code[at]) { at += 1 }
			let word = String(decoding: code[i..<at], as: UTF8.self)
			guard suites.contains(word) || tests.contains(word) else {
				i = at
				continue
			}
			// `.only`, `.skip`, `.each([…])`
			var isEach = false
			while at < code.count, code[at] == UInt8(ascii: ".") {
				var to = at + 1
				while to < code.count, isName(code[to]) { to += 1 }
				let more = String(decoding: code[(at + 1)..<to], as: UTF8.self)
				at = to
				guard ["each", "for", "runIf", "skipIf"].contains(more) else { continue }
				isEach = isEach || more == "each" || more == "for"
				let next = skipSpaces(at)
				if next < code.count, code[next] == UInt8(ascii: "(") { at = end(of: next) } else if next < code.count, code[next] == string { at = next; while at < code.count, code[at] == string { at += 1 } }
			}
			let bracket = skipSpaces(at), start = skipSpaces(bracket + 1)
			guard bracket < code.count, code[bracket] == UInt8(ascii: "("), start < code.count, code[start] == string, let title = title(at: start, in: source) else {
				i = max(at, i + 1)
				line = newlines(source, upTo: i)
				continue
			}
			let own = pattern(title.text, isDynamic: title.isDynamic, isEach: isEach), around = open.map(\.pattern).joined(separator: separator)
			let whole = "^" + (around.isEmpty ? "" : around + separator) + own
			let isSuite = suites.contains(word)
			points.append(TestPoint(line: line, name: title.text, isClass: isSuite, pattern: isSuite ? whole + " " : whole + "$"))
			line = newlines(source, upTo: bracket + 1)
			depth += 1
			if isSuite { open.append((depth, own)) }
			i = bracket + 1
		}
		return points
	}

	/// Names of a suite and its test are joined by a space, or since Vitest 5 by ` > `.
	private static let separator = " (> )?"

	/// A regular expression for the name in a report, as `outer > adds`.
	static func pattern(ofReported name: String) -> String {
		"^" + name.components(separatedBy: " > ").map { escaped($0) }.joined(separator: separator) + "$"
	}

	private static func pattern(_ title: String, isDynamic: Bool, isEach: Bool) -> String {
		if isDynamic { return ".*" }
		guard isEach else { return escaped(title) }
		// `%s` and `$name` stand for the values.
		var result = "", rest = title[...]
		while let match = rest.firstMatch(of: #/%[sdifjoc#$%]|\$[A-Za-z_][\w.]*/#) {
			result += escaped(String(rest[..<match.range.lowerBound])) + ".*"
			rest = rest[match.range.upperBound...]
		}
		return result + escaped(String(rest))
	}

	static func escaped(_ text: String) -> String {
		text.reduce(into: "") { result, character in
			if #"\^$.|?*+()[]{}/"#.contains(character) { result += "\\" }
			result.append(character)
		}
	}

	// MARK: Text

	/// Stands for the bytes of strings.
	private static let string: UInt8 = 1

	private static func isName(_ byte: UInt8) -> Bool { PHPCompletion.isWord(byte) || byte == UInt8(ascii: "$") }

	private static func newlines(_ source: [UInt8], upTo end: Int) -> Int { source[..<min(end, source.count)].count { $0 == 0x0A } }

	/// The code with strings and comments blanked out, byte by byte.
	private static func masked(_ source: [UInt8]) -> [UInt8] {
		var code = source, state = LexState.start, start = 0
		let lexer = JSLexer()
		while start <= source.count {
			let end = source[start...].firstIndex(of: 0x0A) ?? source.count
			var tokens: [Token] = []
			lexer.lex(source[start..<end], state: &state, tokens: &tokens)
			for token in tokens where [.string, .escape, .comment].contains(token.kind) {
				for at in (start + token.start)..<min(start + token.end, end) { code[at] = token.kind == .comment ? 0x20 : string }
			}
			start = end + 1
		}
		return code
	}

	/// The text of the literal at the place. A template with values in it is dynamic.
	private static func title(at start: Int, in source: [UInt8]) -> (text: String, isDynamic: Bool)? {
		let quote = source[start]
		guard "'\"`".utf8.contains(quote) else { return nil }
		var bytes: [UInt8] = [], i = start + 1, isDynamic = false
		while i < source.count, source[i] != quote {
			if source[i] == UInt8(ascii: "\\"), i + 1 < source.count {
				// Escapes other than of a quote or backslash are not worth reading.
				if !"'\"`\\".utf8.contains(source[i + 1]) { isDynamic = true }
				i += 1
			} else if quote == UInt8(ascii: "`"), source[i] == UInt8(ascii: "$"), i + 1 < source.count, source[i + 1] == UInt8(ascii: "{") {
				isDynamic = true
			}
			bytes.append(source[i])
			i += 1
		}
		let text = String(decoding: bytes, as: UTF8.self)
		return i < source.count && !text.isEmpty && !text.contains("\n") ? (text, isDynamic) : nil
	}
}
