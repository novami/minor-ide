import Foundation

/// An SQL statement written in a string of PHP or Go, also in one joined from pieces. The text has the same
/// length as the code, so places in both are the same but for the start.
nonisolated struct EmbeddedSQL: Equatable, Sendable {
	/// Stands for what only the running code knows: a variable, a call, `%s`.
	static let hole: UInt8 = 1

	/// The place in the source.
	let range: Range<Int>
	let sql: [UInt8]
	/// Of the string the statement begins in, nil for a heredoc or a raw string.
	let quote: UInt8?
	/// Backslashes of the language in `sql`, spaces there. They keep the length and are not part of the statement.
	let escapes: [Int]

	init(range: Range<Int>, sql: [UInt8], quote: UInt8?, escapes: [Int] = []) {
		(self.range, self.sql, self.quote, self.escapes) = (range, sql, quote, escapes)
	}

	var text: String { String(decoding: sql, as: UTF8.self) }

	static func at(_ offset: Int, in tree: PHPSyntaxTree) -> EmbeddedSQL? {
		all(in: tree).first { $0.range.lowerBound <= offset && offset <= $0.range.upperBound }
	}

	static func all(in tree: PHPSyntaxTree) -> [EmbeddedSQL] {
		var result: [EmbeddedSQL] = []
		var stack = [0]
		while let node = stack.popLast() {
			switch tree.nodes[node].kind {
			case .literal, .interpolatedString, .binary:
				if let found = read(node, in: tree) {
					result.append(found)
					continue
				}
			default: break
			}
			stack += tree.children(of: node).reversed()
		}
		return result
	}

	// MARK: Reading

	/// The statement of a string or of strings joined by dots.
	static func read(_ node: Int, in tree: PHPSyntaxTree) -> EmbeddedSQL? {
		var pieces: [(range: Range<Int>, style: Style)] = []
		var stack = [node]
		var quote: UInt8?, isLabeled = false, isFirst = true, end = 0
		while let current = stack.popLast() {
			let tokens = Int(tree.nodes[current].firstToken)..<Int(tree.nodes[current].endToken)
			let children = tree.children(of: current)
			switch tree.nodes[current].kind {
			case .binary:
				guard children.count > 1, isDot(after: children[0], in: tree) else {
					if isFirst { return nil }
					end = Int(tree.tokens[tokens.upperBound - 1].end)
					continue
				}
				stack += children.reversed()
				continue
			case .literal:
				let token = tree.tokens[tokens.lowerBound]
				guard token.kind == .string || token.kind == .heredoc, let inner = content(of: token, in: tree) else {
					if isFirst { return nil }
					end = Int(tree.tokens[tokens.upperBound - 1].end)
					continue
				}
				end = inner.upperBound
				if isFirst {
					quote = token.kind == .heredoc ? nil : tree.source[inner.lowerBound - 1]
					isLabeled = token.kind == .heredoc && hasLabel(token, in: tree)
				}
				let style: Style = token.kind == .heredoc ? isNowdoc(token, in: tree) ? .raw : .heredoc
					: tree.source[inner.lowerBound - 1] == UInt8(ascii: "'") ? .single : .double
				if !inner.isEmpty { pieces.append((inner, style)) }
			case .interpolatedString:
				let isClosed = tree.tokens[tokens.upperBound - 1].kind == .stringEnd
				end = Int(isClosed ? tree.tokens[tokens.upperBound - 1].start : tree.tokens[tokens.upperBound - 1].end)
				if isFirst {
					// What a variable begins with is not known.
					guard tokens.count > 1, tree.tokens[tokens.lowerBound + 1].kind == .stringPart else { return nil }
					let start = tree.tokens[tokens.lowerBound]
					quote = tree.source[Int(start.end) - 1] == UInt8(ascii: "\"") ? UInt8(ascii: "\"") : nil
					isLabeled = quote == nil && hasLabel(start, in: tree)
				}
				let style: Style = tree.source[Int(tree.tokens[tokens.lowerBound].end) - 1] == UInt8(ascii: "\"") ? .double : .heredoc
				pieces += tree.tokens[tokens].filter { $0.kind == .stringPart }.map { (Int($0.start)..<Int($0.end), style) }
			default:
				if isFirst { return nil }
				end = Int(tree.tokens[tokens.upperBound - 1].end)
			}
			isFirst = false
		}
		guard let first = pieces.first?.range, first.lowerBound < end, end - first.lowerBound <= 1 << 17,
		      isLabeled || begins(tree.source[first]) else { return nil }
		let range = first.lowerBound..<end
		var sql = [UInt8](repeating: hole, count: range.count)
		var previous: Range<Int>?, escapes: [Int] = []
		for (piece, style) in pieces {
			for i in piece { sql[i - range.lowerBound] = tree.source[i] }
			escapes += unescape(&sql, piece.lowerBound - range.lowerBound..<piece.upperBound - range.lowerBound, style)
			// `'… a = 1 ' . 'AND …'`: nothing stands between the two.
			if let previous, joins(previous.upperBound..<piece.lowerBound, in: tree) {
				let isApart = tree.source[previous.upperBound - 1].isASCIISpace || tree.source[piece.lowerBound].isASCIISpace
				for i in previous.upperBound..<piece.lowerBound { sql[i - range.lowerBound] = isApart ? 0x20 : hole }
			}
			previous = piece
		}
		let found = EmbeddedSQL(range: range, sql: replacingFormats(sql), quote: quote, escapes: escapes)
		return isLabeled || found.isStatement ? found : nil
	}

	/// How PHP reads the backslashes of a string.
	private enum Style { case single, double, heredoc, raw }

	private static func isNowdoc(_ token: PHPToken, in tree: PHPSyntaxTree) -> Bool {
		tree.source[Int(token.start)..<Int(token.end)].prefix { $0 != 0x0A }.contains(UInt8(ascii: "'"))
	}

	private static func isDot(after node: Int, in tree: PHPSyntaxTree) -> Bool {
		var i = Int(tree.nodes[node].endToken)
		while i < tree.tokens.count, tree.tokens[i].isTrivia { i += 1 }
		return i < tree.tokens.count && tree.text(of: tree.tokens[i]) == "."
	}

	/// The text inside the quotes or between the lines of a heredoc.
	private static func content(of token: PHPToken, in tree: PHPSyntaxTree) -> Range<Int>? {
		let start = Int(token.start), end = Int(token.end), source = tree.source
		if token.kind == .heredoc {
			guard let first = source[start..<end].firstIndex(of: 0x0A), let last = source[start..<end].lastIndex(of: 0x0A), first < last else { return nil }
			return first + 1..<last
		}
		// `b'…'` is a string too.
		guard let open = source[start..<end].firstIndex(where: { $0 == UInt8(ascii: "'") || $0 == UInt8(ascii: "\"") }),
		      end - open >= 2, source[end - 1] == source[open] else { return nil }
		return open + 1..<end - 1
	}

	private static func hasLabel(_ token: PHPToken, in tree: PHPSyntaxTree) -> Bool {
		let head = tree.source[Int(token.start)..<Int(token.end)].prefix { $0 != 0x0A }.filter { !$0.isASCIISpace && $0 != UInt8(ascii: "'") && $0 != UInt8(ascii: "\"") }
		return head.elementsEqual("<<<SQL".utf8)
	}

	/// Whether only quotes, dots, spaces and comments are there.
	private static func joins(_ range: Range<Int>, in tree: PHPSyntaxTree) -> Bool {
		var dots = 0, i = range.lowerBound
		while i < range.upperBound {
			let byte = tree.source[i]
			if byte == UInt8(ascii: ".") {
				dots += 1
			} else if !byte.isASCIISpace, byte != UInt8(ascii: "'"), byte != UInt8(ascii: "\"") {
				return false
			}
			i += 1
		}
		return dots == 1
	}

	/// `\'` is a quote, the backslash becomes a space so that places stay the same. Returns where. Other
	/// backslashes belong to the statement, as in `REGEXP '\d'`.
	private static func unescape(_ sql: inout [UInt8], _ range: Range<Int>, _ style: Style) -> [Int] {
		guard style != .raw else { return [] }
		var i = range.lowerBound, found: [Int] = []
		while i + 1 < range.upperBound {
			guard sql[i] == UInt8(ascii: "\\") else {
				i += 1
				continue
			}
			let next = sql[i + 1]
			var meaning: UInt8? = next == UInt8(ascii: "\\") ? next : nil
			switch style {
			case .single: if next == UInt8(ascii: "'") { meaning = next }
			default:
				switch next {
				case UInt8(ascii: "n"): meaning = 0x0A
				case UInt8(ascii: "r"): meaning = 0x0D
				case UInt8(ascii: "t"): meaning = 0x09
				case UInt8(ascii: "$"): meaning = next
				case UInt8(ascii: "\"") where style == .double: meaning = next
				default: break
				}
			}
			if let meaning {
				(sql[i], sql[i + 1]) = (0x20, meaning)
				found.append(i)
			}
			i += 2
		}
		return found
	}

	/// `%s` and `%1$d` of `sprintf()`.
	private static func replacingFormats(_ sql: [UInt8]) -> [UInt8] {
		var result = sql, i = 0
		while i + 1 < sql.count {
			guard sql[i] == UInt8(ascii: "%") else {
				i += 1
				continue
			}
			var end = i + 1
			while end < sql.count, sql[end].isASCIIDigit { end += 1 }
			if end > i + 1, end < sql.count, sql[end] == UInt8(ascii: "$") { end += 1 }
			let isFormat = end < sql.count && "sdiuf".utf8.contains(sql[end]) && (end + 1 == sql.count || !sql[end + 1].isWordByte)
			if isFormat { for at in i...end { result[at] = hole } }
			i = end + (isFormat ? 1 : 0)
		}
		return result
	}

	// MARK: Recognizing

	private static let statements: Set<String> = [
		"ALTER", "CREATE", "DELETE", "DROP", "EXPLAIN", "INSERT", "REPLACE", "SELECT", "TRUNCATE", "UPDATE", "WITH",
	]
	/// The word that comes second in a clause of two.
	private static let clauses: [String: Set<String>] = [
		"AND": [], "CROSS": ["JOIN"], "FROM": [], "GROUP": ["BY"], "HAVING": [], "INNER": ["JOIN"], "JOIN": [], "LEFT": ["JOIN", "OUTER"],
		"LIMIT": [], "ON": ["DUPLICATE", "CONFLICT"], "OR": [], "ORDER": ["BY"], "RETURNING": [], "RIGHT": ["JOIN", "OUTER"], "UNION": [],
		"VALUES": [], "WHERE": [],
	]

	private static func words(_ text: ArraySlice<UInt8>, _ count: Int) -> [String] {
		text.prefix(200).split(maxSplits: count, whereSeparator: \.isASCIISpace).prefix(count).map { String(decoding: $0, as: UTF8.self) }
	}

	/// Whether the text starts like a statement. `Select a file` and `DELETE` alone do not.
	static func begins(_ text: ArraySlice<UInt8>) -> Bool {
		var text = text.drop(while: \.isASCIISpace)
		if text.first == UInt8(ascii: "(") { text = text.dropFirst().drop(while: \.isASCIISpace) }
		// Most strings are told by the first byte.
		guard let first = text.first, "acdeirstuwACDEIRSTUW".utf8.contains(first) else { return false }
		let words = words(text, 2)
		guard let word = words.first, statements.contains(word.uppercased()) else { return false }
		if word == word.uppercased() { return text.count > word.utf8.count || word == "SELECT" }
		guard word == word.lowercased(), words.count > 1 else { return false }
		let line = String(decoding: text.prefix(2000), as: UTF8.self)
		switch word {
		case "select": return line.contains(" from ") || line.contains("\n")
		case "insert", "replace": return words[1] == "into"
		case "delete": return words[1] == "from"
		case "update": return line.contains(" set ")
		default: return false
		}
	}

	/// Whether the text starts with a clause in capitals, as a piece of a joined statement does.
	static func continues(_ text: ArraySlice<UInt8>) -> Bool {
		let text = text.drop(while: \.isASCIISpace), words = words(text, 2)
		guard let first = words.first, text.count > first.utf8.count, let second = clauses[first] else { return false }
		return second.isEmpty || words.count > 1 && second.contains(words[1])
	}

	/// Whether the whole text is a statement and not a sentence.
	var isStatement: Bool {
		let words = Set(text.uppercased().split { !$0.isLetter }.map(String.init))
		guard let first = Self.words(sql.drop { $0.isASCIISpace || $0 == UInt8(ascii: "(") }[...], 1).first else { return false }
		return switch first.uppercased() {
		case "SELECT": words.contains("FROM") || first == "SELECT"
		case "INSERT", "REPLACE": words.contains("INTO") || words.contains("VALUES")
		case "DELETE": words.contains("FROM")
		case "UPDATE": words.contains("SET")
		case "WITH": words.contains("AS")
		case "ALTER", "CREATE", "DROP", "TRUNCATE": !words.isDisjoint(with: ["DATABASE", "FUNCTION", "INDEX", "PROCEDURE", "SCHEMA", "TABLE", "TRIGGER", "VIEW"])
		default: words.contains("SELECT")
		}
	}

	// MARK: Running

	/// A place to fill in before the statement can run.
	struct Blank: Equatable, Sendable {
		var range: Range<Int>
		/// The code or the placeholder there.
		var name: String
		/// `?` and `:name` take a value, code and `?name` stand for a part of the statement.
		var isValue: Bool
	}

	func blanks(in source: [UInt8], dialect: SQLStatements.Dialect) -> [Blank] {
		var result: [Blank] = []
		var i = 0, quote: UInt8?
		while i < sql.count {
			let byte = sql[i]
			var end = i + 1
			if byte == Self.hole {
				while end < sql.count, sql[end] == Self.hole { end += 1 }
				let code = String(decoding: source[range.lowerBound + i..<range.lowerBound + end], as: UTF8.self)
				result.append(Blank(range: i..<end, name: code.trimmingCharacters(in: CharacterSet(charactersIn: " \n\t'\".{}")), isValue: false))
			} else if let open = quote {
				if byte == open { quote = nil }
				// MySQL has quotes behind a backslash too.
				if byte == UInt8(ascii: "\\"), dialect == .mysql, end < sql.count, sql[end] != Self.hole { end += 1 }
			} else if byte == UInt8(ascii: "-"), end < sql.count, sql[end] == byte {
				while end < sql.count, sql[end] != 0x0A { end += 1 }
			} else if byte == UInt8(ascii: "/"), end < sql.count, sql[end] == UInt8(ascii: "*") {
				while end < sql.count, !(sql[end] == UInt8(ascii: "/") && sql[end - 1] == UInt8(ascii: "*") && end > i + 2) { end += 1 }
			} else if byte == UInt8(ascii: "'") || byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "`") {
				quote = byte
			} else if byte == UInt8(ascii: "?"), dialect == .postgresql, end < sql.count, sql[end] == byte {
				// `??` is how PDO writes the operator `?`.
				end += 1
			} else if byte == UInt8(ascii: "$"), end < sql.count, sql[end].isASCIIDigit, i == 0 || !sql[i - 1].isWordByte {
				// `$1` of PostgreSQL.
				while end < sql.count, sql[end].isASCIIDigit { end += 1 }
				if end == sql.count || sql[end] != byte { result.append(Blank(range: i..<end, name: String(decoding: sql[i..<end], as: UTF8.self), isValue: true)) }
			} else if byte == UInt8(ascii: "#"), dialect == .mysql {
				while end < sql.count, sql[end] != 0x0A { end += 1 }
			} else if byte == UInt8(ascii: "?") || byte == UInt8(ascii: ":") && end < sql.count && sql[end].isWordByte && !sql[end].isASCIIDigit
				&& (i == 0 || sql[i - 1] != byte) {
				while end < sql.count, sql[end].isWordByte { end += 1 }
				result.append(Blank(range: i..<end, name: String(decoding: sql[i..<end], as: UTF8.self),
				                    // `?name` and `?order` of Nette Database are parts of the statement, `?1` is a value.
				                    isValue: byte != UInt8(ascii: "?") || end == i + 1 || sql[i + 1].isASCIIDigit))
			}
			i = end
		}
		return result
	}

	/// The statement with the blanks filled in, in their order.
	func filled(_ blanks: [Blank], with values: [String], dialect: SQLStatements.Dialect) -> String {
		var result: [UInt8] = [], at = 0
		var escapes = Set(escapes)
		if dialect == .postgresql {
			// Not a `?` to fill in, that one is never followed by another.
			let filled = Set(blanks.map(\.range.lowerBound))
			var i = 0
			while i + 1 < sql.count {
				let isDoubled = sql[i] == UInt8(ascii: "?") && sql[i + 1] == sql[i] && !filled.contains(i)
				if isDoubled { escapes.insert(i) }
				i += isDoubled ? 2 : 1
			}
		}
		func written(_ range: Range<Int>) -> [UInt8] { range.filter { !escapes.contains($0) }.map { sql[$0] } }
		for (blank, value) in zip(blanks, values) {
			result += written(at..<blank.range.lowerBound)
			let text = !blank.isValue ? value : isInList(blank) ? Self.list(value, dialect) : Self.literal(value, dialect)
			result += text.utf8
			at = blank.range.upperBound
		}
		return String(decoding: result + written(at..<sql.count), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
	}

	/// `IN (?)`, where PHP libraries put a whole list.
	private func isInList(_ blank: Blank) -> Bool {
		var before = sql[..<blank.range.lowerBound].reversed().drop(while: \.isASCIISpace)
		guard before.popFirst() == UInt8(ascii: "("), sql[blank.range.upperBound...].first(where: { !$0.isASCIISpace }) == UInt8(ascii: ")") else { return false }
		let word = before.drop(while: \.isASCIISpace).prefix(while: \.isWordByte).reversed()
		return String(decoding: word, as: UTF8.self).uppercased() == "IN"
	}

	/// `1, 2` or `(1, 2)` as the items between the brackets.
	private static func list(_ value: String, _ dialect: SQLStatements.Dialect) -> String {
		var text = value.trimmingCharacters(in: .whitespaces)[...]
		if text.count > 1, text.first == "(", text.last == ")" { text = text.dropFirst().dropLast() }
		var items = [""], isQuoted = false
		for character in text {
			if character == "'" { isQuoted.toggle() }
			if character == ",", !isQuoted { items.append("") } else { items[items.count - 1].append(character) }
		}
		return items.map { literal($0, dialect) }.joined(separator: ", ")
	}

	/// The value as SQL writes it: numbers, `NULL` and what is quoted or in brackets as it is.
	private static func literal(_ value: String, _ dialect: SQLStatements.Dialect) -> String {
		let text = value.trimmingCharacters(in: .whitespaces)
		if ["NULL", "TRUE", "FALSE"].contains(text.uppercased()) { return text }
		// Not `007`, that is a text. PostgreSQL finds the type of a quoted number itself and compares a text column with no other.
		if dialect != .postgresql, text.wholeMatch(of: #/-?(0|[1-9]\d*)(\.\d+)?/#) != nil { return text }
		if text.count > 1, let first = text.first, let last = text.last, first == "'" && last == "'" || first == "(" && last == ")" { return text }
		let escaped = dialect == .mysql ? text.replacingOccurrences(of: "\\", with: "\\\\") : text
		return "'" + escaped.replacingOccurrences(of: "'", with: "''") + "'"
	}
}
