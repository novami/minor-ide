/// The message of a breakpoint that logs: `User {$user->id} saved`.
nonisolated enum LogMessage {
	enum Part: Equatable { case text(String), expression(String) }

	/// Braces of an expression may nest. One that is not closed is text.
	static func parts(of message: String) -> [Part] {
		var parts: [Part] = [], text = ""
		var rest = Substring(message)
		while let character = rest.first {
			var depth = 0
			if character == "{", let end = rest.firstIndex(where: { one in
				if one == "{" { depth += 1 } else if one == "}" { depth -= 1 }
				return depth == 0
			}), rest.index(after: rest.startIndex) < end {
				if !text.isEmpty { parts.append(.text(text)) }
				text = ""
				parts.append(.expression(String(rest[rest.index(after: rest.startIndex)..<end])))
				rest = rest[rest.index(after: end)...]
			} else {
				text.append(character)
				rest = rest.dropFirst()
			}
		}
		if !text.isEmpty { parts.append(.text(text)) }
		return parts
	}
}
