import Foundation

/// A reply in the second version of the protocol, which every server speaks.
nonisolated enum RedisReply: Equatable, Sendable {
	case text(String)
	case error(String)
	case integer(Int64)
	/// Nil for a value that does not exist.
	case bulk([UInt8]?)
	case array([RedisReply]?)

	static func encoded(_ arguments: [[UInt8]]) -> [UInt8] {
		var bytes = Array("*\(arguments.count)\r\n".utf8)
		for argument in arguments { bytes += Array("$\(argument.count)\r\n".utf8) + argument + [0x0D, 0x0A] }
		return bytes
	}

	var elements: [RedisReply] {
		if case .array(let items?) = self { return items }
		return []
	}

	var bytes: [UInt8]? {
		switch self {
		case .bulk(let bytes): bytes
		case .text(let text): Array(text.utf8)
		case .integer(let number): Array(String(number).utf8)
		default: nil
		}
	}

	var value: DatabaseValue {
		switch self {
		case .integer(let number): return .integer(number)
		case .bulk(nil), .array(nil): return .null
		case .bulk(let bytes?):
			guard let text = String(validating: bytes, as: UTF8.self) else { return .blob(bytes.count) }
			return .text(Self.cut(text))
		case .text(let text), .error(let text): return .text(Self.cut(text))
		case .array(let items?): return .text(Self.cut(Self.described(items)))
		}
	}

	private static func cut(_ text: String) -> String { text.utf8.count > DatabaseLimits.text ? String(text.prefix(DatabaseLimits.text)) : text }

	/// A nested array on one line.
	private static func described(_ items: [RedisReply]) -> String {
		var text = "["
		for (i, item) in items.enumerated() where text.utf8.count <= DatabaseLimits.text {
			if i > 0 { text += ", " }
			switch item {
			case .bulk(let bytes?): text += RedisCommand.quoted(bytes)
			case .bulk(nil), .array(nil): text += "nil"
			case .integer(let number): text += String(number)
			case .text(let word), .error(let word): text += word
			case .array(let inner?): text += described(inner)
			}
		}
		return text + "]"
	}

	/// The reply as a table: pairs as two columns, a stream with a column for each field.
	func table(for arguments: [[UInt8]], limit: Int) -> QueryResult {
		let name = RedisCommand.name(arguments)
		let options = Set(arguments.dropFirst().map { RedisCommand.name([$0]) })
		var result = QueryResult()
		guard case .array(var items?) = self else {
			if name == "INFO", let bytes {
				let lines = String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline)
				result.columns = ["field", "value"]
				result.rows = lines.map { line in
					let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
					return [.text(parts[0]), parts.count > 1 && !line.hasPrefix("#") ? .text(parts[1]) : .null]
				}
				return Self.limited(result, limit)
			}
			result.columns = ["value"]
			result.rows = [[value]]
			return result
		}
		let isScan = ["SCAN", "HSCAN", "SSCAN", "ZSCAN"].contains(name) && items.count == 2
		if isScan {
			// A cursor other than zero means that there is more.
			result.truncated = items[0].bytes != [UInt8(ascii: "0")]
			items = items[1].elements
		}
		let pairs: (String, String)? = switch name {
		case "HGETALL": ("field", "value")
		case "HSCAN": options.contains("NOVALUES") ? nil : ("field", "value")
		case "CONFIG" where options.contains("GET"): ("field", "value")
		case "ZSCAN": ("member", "score")
		case "HRANDFIELD" where options.contains("WITHVALUES"): ("field", "value")
		default: options.contains("WITHSCORES") ? ("member", "score") : nil
		}
		if let pairs, items.count.isMultiple(of: 2), !items.contains(where: { if case .array = $0 { true } else { false } }) {
			result.columns = [pairs.0, pairs.1]
			result.rows = stride(from: 0, to: items.count, by: 2).map { [items[$0].value, items[$0 + 1].value] }
		} else if ["XRANGE", "XREVRANGE"].contains(name) {
			let entries = items.map { (id: $0.elements.first?.value ?? .null, fields: $0.elements.last?.elements ?? []) }
			var columns: [String] = []
			for entry in entries {
				for i in stride(from: 0, to: entry.fields.count - 1, by: 2) where columns.count < 100 {
					let field = String(decoding: entry.fields[i].bytes ?? [], as: UTF8.self)
					if !columns.contains(field) { columns.append(field) }
				}
			}
			result.columns = ["id"] + columns
			result.rows = entries.map { entry in
				var row = [entry.id] + Array(repeating: DatabaseValue.null, count: columns.count)
				for i in stride(from: 0, to: entry.fields.count - 1, by: 2) {
					if let place = columns.firstIndex(of: String(decoding: entry.fields[i].bytes ?? [], as: UTF8.self)) { row[place + 1] = entry.fields[i + 1].value }
				}
				return row
			}
		} else {
			result.columns = ["#", "value"]
			result.rows = items.enumerated().map { [.integer(Int64($0.offset + 1)), $0.element.value] }
		}
		return Self.limited(result, limit)
	}

	private static func limited(_ result: QueryResult, _ limit: Int) -> QueryResult {
		guard result.rows.count > limit else { return result }
		var result = result
		result.rows = Array(result.rows.prefix(limit))
		result.truncated = true
		return result
	}
}

/// An error the server answered with. The connection goes on.
nonisolated struct RedisServerError: ServerReplyError {
	let message: String
	var isInterruption: Bool { false }
	var isFatal: Bool { false }
}
