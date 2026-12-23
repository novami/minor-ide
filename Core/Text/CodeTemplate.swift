import Foundation

/// The user's own piece of code, offered by the completion under its name. Kept as "templates" in the
/// user's settings.json.
///
/// `$1`, `$2`… and `${1:text}` are the places Tab visits, `$0` the last one. Any other `$` and every
/// backslash is code, so PHP needs no escaping. `\$1` writes a `$1`.
nonisolated public struct CodeTemplate: Sendable, Equatable {
	public var name: String
	/// A language id of settings.json, "*" for all.
	public var language: String
	public var detail: String
	public var text: String

	public init(name: String, language: String, detail: String = "", text: String) {
		(self.name, self.language, self.detail, self.text) = (name, language, detail, text)
	}

	init?(_ json: JSONValue) {
		guard let name = json["name"]?.stringValue, let text = json["text"]?.stringValue else { return nil }
		self.init(name: name, language: json["language"]?.stringValue ?? "*", detail: json["description"]?.stringValue ?? "", text: text)
		guard isComplete else { return nil }
	}

	public var json: JSONValue {
		var object: [String: JSONValue] = ["name": .string(name), "language": .string(language), "text": .string(text)]
		if !detail.isEmpty { object["description"] = .string(detail) }
		return .object(object)
	}

	/// A name is one word, as completion takes the word before the caret.
	public static func isName(_ name: String) -> Bool {
		guard let first = name.utf8.first, !(0x30...0x39).contains(first) else { return false }
		return name.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || $0 == 0x5F || $0 >= 0x80 }
	}

	public var isComplete: Bool { Self.isName(name) && !text.isEmpty }

	public func applies(to language: String) -> Bool { self.language == "*" || self.language == language }

	/// The proposal of the completion. Tabs at the start of lines become `indent`.
	public func item(indent: String) -> CompletionItem? {
		let lines = text.components(separatedBy: "\n").map { line -> String in
			let tabs = line.prefix { $0 == "\t" }.count
			return String(repeating: indent, count: tabs) + String(line.dropFirst(tabs))
		}
		let source = Self.snippetSource(lines.joined(separator: "\n"))
		var item = CompletionItem(["label": .string(name), "kind": 15, "insertText": .string(source), "insertTextFormat": 2, "sortText": ""])
		if !detail.isEmpty { item?.detail = detail }
		item?.documentation = Snippet(parsing: source).text
		item?.resolved = true
		item?.isTemplate = true
		return item
	}

	/// The text in the syntax of `Snippet`, where more characters have a meaning.
	static func snippetSource(_ text: String) -> String {
		let bytes = Array(text.utf8)
		var out: [UInt8] = [], i = 0
		func isDigit(_ at: Int) -> Bool { at < bytes.count && (0x30...0x39).contains(bytes[at]) }
		/// The end of the stop that starts at `at` and its text, nil when it is none.
		func stop(_ at: Int) -> (end: Int, source: [UInt8])? {
			guard at < bytes.count, bytes[at] == 0x24 else { return nil } // $
			var j = at + 1
			let braced = j < bytes.count && bytes[j] == 0x7B // {
			if braced { j += 1 }
			let digits = j
			while isDigit(j) { j += 1 }
			guard j > digits else { return nil }
			let number = bytes[digits..<j]
			guard braced else { return (j, [0x24, 0x7B] + number + [0x7D]) }
			guard j < bytes.count else { return nil }
			if bytes[j] == 0x7D { return (j + 1, [0x24, 0x7B] + number + [0x7D]) }
			guard bytes[j] == 0x3A, let close = bytes[j...].firstIndex(of: 0x7D) else { return nil } // :
			let inner = bytes[(j + 1)..<close].flatMap { $0 == 0x24 || $0 == 0x5C ? [0x5C, $0] : [$0] }
			return (close + 1, [0x24, 0x7B] + number + [0x3A] + inner + [0x7D])
		}
		while i < bytes.count {
			if bytes[i] == 0x5C, stop(i + 1) != nil { // \
				out += [0x5C, 0x24]
				i += 2
			} else if let found = stop(i) {
				out += found.source
				i = found.end
			} else {
				if bytes[i] == 0x24 || bytes[i] == 0x5C { out.append(0x5C) }
				out.append(bytes[i])
				i += 1
			}
		}
		return String(decoding: out, as: UTF8.self)
	}

	/// Code taken over as it is: what would read as a stop is escaped.
	public static func escaping(_ code: String) -> String {
		code.replacingOccurrences(of: #"\$(?=\d|\{\d)"#, with: #"\\\$"#, options: .regularExpression)
	}
}
