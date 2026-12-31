import Foundation

/// Tells whether two default values mean the same, however a server writes them: `0` and `'0'`, `now()` and
/// `CURRENT_TIMESTAMP`, `'a'` and `'a'::character varying`. Servers rewrite expressions, so of those only the presence counts.
nonisolated enum DefaultValue {
	private enum Meaning: Equatable {
		case none, unknown, value(String)
	}

	private enum Kind { case number, bits, truth, text, name, date, list, other }

	/// `type` as `SchemaComparison.canonical` gives it.
	static func isSame(_ mine: String?, _ theirs: String?, type: String, _ dialect: SQLStatements.Dialect) -> Bool {
		let one = meaning(of: mine, type, dialect), other = meaning(of: theirs, type, dialect)
		if one == other { return true }
		// By its settings a server gives this type a value by itself.
		if dialect == .mysql, one == .none, type.hasPrefix("timestamp") { return true }
		return one != .none && other != .none && (one == .unknown || other == .unknown)
	}

	private static func meaning(of sql: String?, _ type: String, _ dialect: SQLStatements.Dialect) -> Meaning {
		guard let sql else { return .none }
		let text = bare(sql, dialect), kind = kind(of: type, dialect), lowered = text.lowercased()
		if lowered.isEmpty || lowered == "null" { return .none }
		if let time = time(lowered) { return .value(time) }
		if let (inside, isBits) = string(text, dialect) {
			if kind == .bits { return isBits ? Int(inside, radix: 2).map { .value(String($0)) } ?? .unknown : .unknown }
			return literal(inside, kind, type)
		}
		if lowered == "true" || lowered == "false" {
			return literal(dialect == .postgresql ? lowered : lowered == "true" ? "1" : "0", kind, type)
		}
		let number = text.replacingOccurrences(of: " ", with: "")
		guard isNumber(number) else { return .unknown }
		return kind == .bits ? .value(number) : literal(number, kind, type)
	}

	/// Without parentheses around and casts behind.
	private static func bare(_ sql: String, _ dialect: SQLStatements.Dialect) -> String {
		var text = sql.trimmingCharacters(in: .whitespacesAndNewlines)
		while true {
			if text.hasPrefix("("), closing(text) == text.index(before: text.endIndex) {
				text = String(text.dropFirst().dropLast())
			} else if dialect == .postgresql, let cast = text.range(of: #"::\s*[A-Za-z_"][\w ."]*(\([\d, ]*\))?[\w ]*(\[\d*\])*$"#, options: .regularExpression) {
				text = String(text[..<cast.lowerBound])
			} else {
				return text
			}
			text = text.trimmingCharacters(in: .whitespacesAndNewlines)
		}
	}

	/// The end of the parentheses that the text starts with.
	private static func closing(_ text: String) -> String.Index? {
		var depth = 0, quote: Character?
		for at in text.indices {
			let character = text[at]
			if let open = quote {
				if character == open { quote = nil }
			} else if character == "'" || character == "\"" {
				quote = character
			} else if character == "(" {
				depth += 1
			} else if character == ")" {
				depth -= 1
				if depth == 0 { return at }
			}
		}
		return nil
	}

	private static func time(_ lowered: String) -> String? {
		let name = lowered.replacingOccurrences(of: #"\s*\(\s*\d*\s*\)$"#, with: "", options: .regularExpression)
		return switch name {
		case "current_timestamp", "localtimestamp", "localtime": "now"
		case "now", "transaction_timestamp": lowered == name ? nil : "now"
		case "current_date", "current_time": name
		default: nil
		}
	}

	/// What a text in quotes holds, also `N'a'`, `E'a\n'` and `_utf8'a'`, nil when it is not all. `isBits` of `b'01'`.
	private static func string(_ text: String, _ dialect: SQLStatements.Dialect) -> (inside: String, isBits: Bool)? {
		guard let start = text.firstIndex(where: { $0 == "'" || $0 == "\"" && dialect != .postgresql }) else { return nil }
		let prefix = text[..<start].trimmingCharacters(in: .whitespaces).lowercased(), mark = text[start]
		guard ["", "n", "e", "b"].contains(prefix) || prefix.hasPrefix("_") && !prefix.contains(" ") else { return nil }
		let hasEscapes = dialect == .mysql || prefix == "e"
		var inside = "", at = text.index(after: start)
		while at < text.endIndex {
			let character = text[at], next = text.index(after: at)
			if character == mark {
				if next == text.endIndex { return (inside, prefix == "b") }
				guard text[next] == mark else { return nil }
				inside.append(mark)
				at = text.index(after: next)
			} else if character == "\\", hasEscapes, next < text.endIndex {
				inside.append(["n": "\n", "t": "\t", "r": "\r", "0": "\0"][text[next]] ?? text[next])
				at = text.index(after: next)
			} else {
				inside.append(character)
				at = next
			}
		}
		return nil
	}

	private static func isNumber(_ text: String) -> Bool {
		text.range(of: #"^[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?$"#, options: .regularExpression) != nil
	}

	private static func literal(_ text: String, _ kind: Kind, _ type: String) -> Meaning {
		switch kind {
		case .number:
			let text = text.trimmingCharacters(in: .whitespaces)
			guard isNumber(text), let number = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) else { return .unknown }
			return .value("\(number)")
		case .truth:
			let lowered = text.lowercased()
			if ["true", "t", "yes", "y", "on", "1"].contains(lowered) { return .value("true") }
			return ["false", "f", "no", "n", "off", "0"].contains(lowered) ? .value("false") : .unknown
		case .text:
			// This type does not keep spaces at the end.
			return .value(type.hasPrefix("char") && !type.contains("varying") ? String(text.reversed().drop { $0 == " " }.reversed()) : text)
		case .name: return .value(text.lowercased())
		case .date:
			guard !text.hasPrefix("-"), !text.contains(where: { $0.isLetter && $0 != "T" }) else { return .unknown }
			// `2020-01-01` is as good as `2020-01-01 00:00:00.000`.
			var parts = text.split(whereSeparator: { !$0.isNumber }).map { Int($0) ?? -1 }
			while parts.last == 0 { parts.removeLast() }
			// A number without marks, as `20200101`.
			return parts.count == 1 && parts[0] > 9999 ? .unknown : .value(parts.map(String.init).joined(separator: "-"))
		case .list:
			let text = text.filter { !$0.isWhitespace }
			// The server puts the members in an order of its own.
			return text.contains(",") || text.contains("\"") ? .unknown : .value(text)
		case .bits, .other: return .unknown
		}
	}

	private static func kind(of type: String, _ dialect: SQLStatements.Dialect) -> Kind {
		let name = String(type.prefix { $0 != "(" && $0 != " " })
		switch dialect {
		case .mysql:
			switch name {
			case "tinyint", "smallint", "mediumint", "int", "bigint", "decimal", "double", "float", "year": return .number
			case "bit": return .bits
			case "char", "varchar", "tinytext", "text", "mediumtext", "longtext", "json": return .text
			case "enum", "set", "uuid": return .name
			case "date", "datetime", "timestamp", "time": return .date
			default: return .other
			}
		case .postgresql:
			if type.hasSuffix("[]") || name == "jsonb" { return .list }
			switch name {
			case "integer", "bigint", "smallint", "numeric", "real", "double": return .number
			case "boolean": return .truth
			case "character", "text", "citext", "json", "bit": return .text
			// With a zone the value is told in that of the connection.
			case "date", "timestamp", "time": return type.contains("with time zone") ? .other : .date
			case "interval", "money", "bytea", "inet", "cidr", "macaddr", "macaddr8", "point", "line", "lseg", "box", "path", "polygon", "circle", "xml", "tsvector", "tsquery": return .other
			default: return .name
			}
		case .sqlite:
			let isNumber = ["int", "num", "dec", "real", "floa", "doub", "bool"].contains { type.contains($0) }
			return isNumber ? .number : .text
		case .redis: return .other
		}
	}
}
