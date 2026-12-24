import Foundation

/// Which test the caret is in: reads only as much Go as that takes, so that braces and
/// words inside comments and strings do not count.
nonisolated enum GoTestLocator {
	private struct Token {
		enum Kind { case word, string, mark }
		let kind: Kind
		let text: Substring
		let line: Int
		let isAtStart: Bool
	}

	/// The `-test.run` pattern for the test, or the subtest of it, around `line` (0-based):
	/// the test's body or the comment right above it. A subtest counts when its name is a
	/// literal. One named by a variable selects what surrounds it.
	static func pattern(in source: String, line: Int) -> String? {
		let (tokens, commentLines) = scan(source)
		for (i, token) in tokens.enumerated() where token.isAtStart && token.text == "func" && i + 2 < tokens.count {
			let name = tokens[i + 1]
			guard isTestName(name.text), tokens[i + 2].text == "(", let parameters = closing(tokens, i + 2),
			      !tokens[i + 2..<parameters].contains(where: { $0.text == "M" }),
			      parameters + 1 < tokens.count, tokens[parameters + 1].text == "{",
			      let end = closing(tokens, parameters + 1) else { continue }
			var first = token.line
			while commentLines.contains(first - 1) { first -= 1 }
			guard line >= first, line <= tokens[end].line else { continue }
			return (["^\(name.text)$"] + subtests(tokens, in: parameters + 1..<end, line: line)).joined(separator: "/")
		}
		return nil
	}

	/// The lines (0-based) and names of the test functions.
	static func tests(in source: String) -> [(line: Int, name: String)] {
		let tokens = scan(source).0
		return tokens.indices.compactMap { i in
			guard tokens[i].isAtStart, tokens[i].text == "func", i + 4 < tokens.count, isTestName(tokens[i + 1].text),
			      tokens[i + 2].text == "(", let end = closing(tokens, i + 2),
			      !tokens[i + 2..<end].contains(where: { $0.text == "M" }) else { return nil }
			return (tokens[i].line, String(tokens[i + 1].text))
		}
	}

	private static func isTestName(_ name: Substring) -> Bool {
		guard name.hasPrefix("Test") else { return false }
		return name.dropFirst(4).first.map { !$0.isLowercase } ?? true
	}

	/// The patterns of the nested `x.Run("name", func…)` calls around the line, outermost first.
	private static func subtests(_ tokens: [Token], in body: Range<Int>, line: Int) -> [String] {
		var result: [String] = []
		var limit = body.upperBound
		var i = body.lowerBound
		while i < limit {
			defer { i += 1 }
			guard i + 2 < limit, tokens[i].text == ".", tokens[i + 1].text == "Run", tokens[i + 2].text == "(",
			      let end = closing(tokens, i + 2), line >= tokens[i + 1].line, line <= tokens[end].line,
			      let comma = secondArgument(tokens, in: i + 3..<end), tokens[comma + 1].text == "func" else { continue }
			guard comma == i + 4, tokens[i + 3].kind == .string, let name = value(of: tokens[i + 3].text) else { break }
			result += segments(name)
			// Only what lies inside this call can be nested in it.
			limit = end
		}
		return result
	}

	/// The comma ending the first argument of a call.
	private static func secondArgument(_ tokens: [Token], in arguments: Range<Int>) -> Int? {
		var depth = 0
		for i in arguments where tokens[i].kind == .mark {
			switch tokens[i].text {
			case "(", "[", "{": depth += 1
			case ")", "]", "}": depth -= 1
			case "," where depth == 0: return i
			default: break
			}
		}
		return nil
	}

	/// As `go test` names a subtest: spaces become underscores, a slash starts a level.
	private static func segments(_ name: String) -> [String] {
		let rewritten = String(name.map { $0.isWhitespace ? "_" : $0 })
		return rewritten.split(separator: "/", omittingEmptySubsequences: false).map {
			"^" + NSRegularExpression.escapedPattern(for: String($0)) + "$"
		}
	}

	/// Nil for escapes other than the common ones.
	private static func value(of literal: Substring) -> String? {
		let inner = literal.dropFirst().dropLast()
		if literal.first == "`" { return String(inner) }
		var result = "", escaped = false
		for character in inner {
			if escaped {
				switch character {
				case "\"", "\\": result.append(character)
				case "t", "n": result.append(" ")
				default: return nil
				}
				escaped = false
			} else if character == "\\" {
				escaped = true
			} else {
				result.append(character)
			}
		}
		return result
	}

	/// The index of the mark closing the one at `open`.
	private static func closing(_ tokens: [Token], _ open: Int) -> Int? {
		let opening = tokens[open].text, closingMark: Substring = opening == "(" ? ")" : "}"
		var depth = 0
		for i in open..<tokens.count where tokens[i].kind == .mark {
			if tokens[i].text == opening { depth += 1 }
			if tokens[i].text == closingMark {
				depth -= 1
				if depth == 0 { return i }
			}
		}
		return nil
	}

	/// The tokens, and the lines holding nothing but comments.
	private static func scan(_ source: String) -> ([Token], Set<Int>) {
		var tokens: [Token] = []
		var commented: Set<Int> = [], code: Set<Int> = []
		var index = source.startIndex, line = 0, lineStart = source.startIndex

		/// Moves past `end`, counting lines.
		func advance(to end: String.Index, comment: Bool) {
			while index < end {
				if comment { commented.insert(line) } else { code.insert(line) }
				if source[index].isNewline {
					line += 1
					lineStart = source.index(after: index)
				}
				index = source.index(after: index)
			}
		}

		func add(_ kind: Token.Kind, to end: String.Index) {
			tokens.append(Token(kind: kind, text: source[index..<end], line: line, isAtStart: index == lineStart))
			advance(to: end, comment: false)
		}

		while index < source.endIndex {
			let character = source[index], rest = source[index...]
			if rest.hasPrefix("//") {
				advance(to: rest.firstIndex(where: \.isNewline) ?? source.endIndex, comment: true)
			} else if rest.hasPrefix("/*") {
				advance(to: rest.dropFirst(2).range(of: "*/")?.upperBound ?? source.endIndex, comment: true)
			} else if character == "\"" || character == "'" || character == "`" {
				var end = source.index(after: index)
				while end < source.endIndex, source[end] != character, character == "`" || !source[end].isNewline {
					if source[end] == "\\", character != "`" { end = source.index(after: end) }
					if end < source.endIndex { end = source.index(after: end) }
				}
				add(.string, to: end < source.endIndex ? source.index(after: end) : end)
			} else if character.isLetter || character.isNumber || character == "_" {
				add(.word, to: rest.firstIndex { !($0.isLetter || $0.isNumber || $0 == "_") } ?? source.endIndex)
			} else if character.isWhitespace {
				index = source.index(after: index)
				if character.isNewline {
					line += 1
					lineStart = index
				}
			} else {
				add(.mark, to: source.index(after: index))
			}
		}
		return (tokens, commented.subtracting(code))
	}
}
