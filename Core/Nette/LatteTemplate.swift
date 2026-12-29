import Foundation

/// The tags and `n:` attributes of a Latte 3 template, without parsing the PHP inside them
/// or the HTML around them.
nonisolated struct LatteTemplate {
	struct Tag: Equatable {
		/// Empty for `{/}`; "=" for an expression printed without a name.
		let name: String
		let closing: Bool
		/// `{tag /}`, which needs no closing tag.
		let void: Bool
		/// The whole tag with its braces.
		let range: Range<Int>
		/// What follows the name.
		let arguments: Range<Int>
	}

	struct Attribute: Equatable {
		/// Without `n:`.
		let name: String
		/// Inside the quotes, if any.
		let value: Range<Int>
	}

	/// Why the tags do not pair. Only the first problem, as the rest may follow from it.
	struct Problem: Equatable {
		enum Code: Equatable {
			case unterminatedTag, unterminatedComment
			case unclosed(String)
			/// A closing tag with nothing to close.
			case unopened(String)
			/// A closing tag where another one is due.
			case mismatched(found: String, expected: String)
		}

		let code: Code
		let range: Range<Int>
	}

	private(set) var tags: [Tag] = []
	private(set) var attributes: [Attribute] = []
	private var unterminated: Problem?

	/// Tags of Latte and of the Nette extensions that need a closing tag.
	static let paired: Set<String> = [
		"block", "cache", "capture", "define", "embed", "first", "for", "foreach", "form", "formContainer", "formContext",
		"if", "ifCurrent", "ifchanged", "ifset", "iterateWhile", "label", "last", "sep", "snippet", "snippetArea",
		"spaceless", "switch", "syntax", "translate", "try", "while",
	]

	init(source: [UInt8]) {
		var i = 0
		while i < source.count {
			switch source[i] {
			case UInt8(ascii: "{"):
				if i + 1 < source.count, source[i + 1] == UInt8(ascii: "*") {
					guard let end = Self.find("*}", in: source, from: i + 2) else {
						unterminated = Problem(code: .unterminatedComment, range: i..<i + 2)
						return
					}
					i = end + 2
				} else if Self.opensTag(source, at: i) {
					guard let tag = Self.tag(source, at: i) else {
						unterminated = Problem(code: .unterminatedTag, range: i..<Self.lineEnd(source, from: i))
						return
					}
					tags.append(tag)
					i = tag.range.upperBound
					// Between these two nothing but the closing tag is read.
					if tag.name == "syntax", !tag.closing, source[tag.arguments].starts(with: "off".utf8)
						|| source[tag.arguments].starts(with: "double".utf8) {
						// Back to the closing tag's brace, never before this position.
						i = Self.find("/syntax}", in: source, from: i).map { source[i..<$0].lastIndex(of: UInt8(ascii: "{")) ?? $0 } ?? source.count
					}
				} else {
					i += 1
				}
			case UInt8(ascii: "n") where i + 1 < source.count && source[i + 1] == UInt8(ascii: ":") && i > 0 && Self.isSpace(source[i - 1]):
				i = attribute(source, at: i)
			default:
				i += 1
			}
		}
	}

	/// The first place where tags do not pair.
	var problem: Problem? {
		var open: [(tag: Tag, nested: Bool)] = []
		for tag in tags {
			if tag.closing {
				guard tag.name.isEmpty || Self.paired.contains(tag.name) else { continue }
				guard let last = open.last?.tag else {
					return Problem(code: .unopened(tag.name), range: tag.range)
				}
				guard tag.name.isEmpty || tag.name == last.name else {
					return Problem(code: .mismatched(found: tag.name, expected: last.name), range: tag.range)
				}
				open.removeLast()
			} else if !tag.void && Self.paired.contains(tag.name) {
				open.append((tag, !open.isEmpty))
			}
		}
		if let unterminated { return unterminated }
		// A block at the top level may run to the end of the file, as may `{syntax}`.
		return open.last { $0.tag.name != "syntax" && ($0.tag.name != "block" || $0.nested) }
			.map { Problem(code: .unclosed($0.tag.name), range: $0.tag.range) }
	}

	/// From each tag of the name to its closing one.
	func ranges(of name: String, end: Int) -> [Range<Int>] { pairs(end: end).filter { $0.tag.name == name }.map(\.range) }

	/// The tags that need a closing one, from their start to its end. Those left open reach to `end`.
	func pairs(end: Int) -> [(tag: Tag, range: Range<Int>)] {
		var result: [(tag: Tag, range: Range<Int>)] = []
		var open: [Tag] = []
		for tag in tags where tag.closing || !tag.void && Self.paired.contains(tag.name) {
			if !tag.closing {
				open.append(tag)
			} else if let last = open.last, tag.name.isEmpty || tag.name == last.name {
				open.removeLast()
				result.append((last, last.range.lowerBound..<tag.range.upperBound))
			}
		}
		return result + open.map { ($0, $0.range.lowerBound..<end) }
	}

	/// The HTML element that has the attribute, nil when its end is not found.
	func element(of attribute: Attribute, in source: [UInt8]) -> Range<Int>? {
		let less = UInt8(ascii: "<"), slash = UInt8(ascii: "/")
		guard let start = source[..<attribute.value.lowerBound].lastIndex(of: less) else { return nil }
		func isName(_ at: Int) -> Bool { at < source.count && (Self.isWord(source[at]) || source[at] == UInt8(ascii: "-") || source[at] == UInt8(ascii: ":")) }
		var end = start + 1
		while isName(end) { end += 1 }
		let name = source[start + 1..<end].map { $0 | 0x20 }
		guard !name.isEmpty else { return nil }
		let skipped = Dictionary(tags.map { ($0.range.lowerBound, $0.range.upperBound) }) { first, _ in first }
		var i = attribute.value.upperBound, depth = 0, quote: UInt8?
		if i < source.count, "\"'".utf8.contains(source[i]) { i += 1 }
		while i < source.count {
			if let next = skipped[i] {
				i = next
				continue
			}
			if depth == 0 {
				// Still in the opening tag.
				if quote != nil { if source[i] == quote { quote = nil } } else if "\"'".utf8.contains(source[i]) { quote = source[i] } else if source[i] == UInt8(ascii: ">") {
					if source[i - 1] == slash || Self.voidElements.contains(String(decoding: name, as: UTF8.self)) { return start..<i + 1 }
					depth = 1
				}
			} else if source[i] == less {
				let closes = i + 1 < source.count && source[i + 1] == slash, from = i + (closes ? 2 : 1), to = from + name.count
				if to <= source.count, !isName(to), source[from..<to].elementsEqual(name, by: { $0 | 0x20 == $1 }) {
					depth += closes ? -1 : 1
					if depth == 0 { return start..<to }
				}
			}
			i += 1
		}
		return nil
	}

	private static let voidElements: Set<String> = ["area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr"]

	/// Reads `n:name="…"` or `n:name=…` and returns where to continue.
	private mutating func attribute(_ source: [UInt8], at start: Int) -> Int {
		var i = start + 2
		while i < source.count, Self.isWord(source[i]) || source[i] == UInt8(ascii: "-") { i += 1 }
		let name = String(decoding: source[start + 2..<i], as: UTF8.self)
		guard i + 1 < source.count, source[i] == UInt8(ascii: "=") else { return i }
		let quoted = source[i + 1] == UInt8(ascii: "\"") || source[i + 1] == UInt8(ascii: "'")
		let from = quoted ? i + 2 : i + 1
		guard let end = quoted ? source[from...].firstIndex(of: source[i + 1])
			: source[from...].firstIndex(where: { Self.isSpace($0) || "\"'<>".utf8.contains($0) }) ?? source.count else { return i }
		let value = from..<end
		attributes.append(Attribute(name: name, value: value))
		// The element's content is plain text. Skip to its closing tag.
		if name == "syntax", let element = source[..<start].lastIndex(of: UInt8(ascii: "<")) {
			var last = element + 1
			while last < start, Self.isWord(source[last]) || source[last] == UInt8(ascii: "-") { last += 1 }
			let closing = "</" + String(decoding: source[element + 1..<last], as: UTF8.self)
			return Self.find(closing, in: source, from: end) ?? source.count
		}
		return quoted ? end + 1 : end
	}

	static func opensTag(_ source: [UInt8], at i: Int) -> Bool {
		i + 1 < source.count && !isSpace(source[i + 1]) && !"'\"{}".utf8.contains(source[i + 1])
	}

	/// The tag opened at `start`, nil when it is not closed.
	static func tag(_ source: [UInt8], at start: Int) -> Tag? {
		var i = start + 1
		let closing = source[i] == UInt8(ascii: "/")
		if closing { i += 1 }
		let nameStart = i
		while i < source.count, isWord(source[i]) { i += 1 }
		var name = String(decoding: source[nameStart..<i], as: UTF8.self)
		// `{foo()}` and `{Foo::bar}` print an expression.
		let rest = source[i...].prefix(2)
		if name.isEmpty || rest.first == UInt8(ascii: "(") || rest.first == UInt8(ascii: "\\") || rest.elementsEqual("::".utf8) {
			name = closing && name.isEmpty ? "" : "="
			i = nameStart
		}
		let arguments = i
		var depth = 0
		while i < source.count {
			switch source[i] {
			case UInt8(ascii: "'"), UInt8(ascii: "\""):
				guard let end = stringEnd(source, from: i) else { return nil }
				i = end
			case UInt8(ascii: "/") where i + 1 < source.count && source[i + 1] == UInt8(ascii: "*"):
				guard let end = find("*/", in: source, from: i + 2) else { return nil }
				i = end + 1
			case UInt8(ascii: "{"):
				depth += 1
			case UInt8(ascii: "}") where depth > 0:
				depth -= 1
			case UInt8(ascii: "}"):
				let void = i > arguments && source[i - 1] == UInt8(ascii: "/")
				var end = void ? i - 1 : i
				var from = arguments
				while from < end, isSpace(source[from]) { from += 1 }
				while end > from, isSpace(source[end - 1]) { end -= 1 }
				return Tag(name: name, closing: closing, void: void, range: start..<i + 1, arguments: from..<end)
			default:
				break
			}
			i += 1
		}
		return nil
	}

	/// The closing quote of the string opened at `start`.
	private static func stringEnd(_ source: [UInt8], from start: Int) -> Int? {
		var i = start + 1
		while i < source.count {
			if source[i] == source[start] { return i }
			i += source[i] == UInt8(ascii: "\\") ? 2 : 1
		}
		return nil
	}

	static func find(_ needle: String, in source: [UInt8], from start: Int) -> Int? {
		let bytes = Array(needle.utf8)
		guard !bytes.isEmpty, start <= source.count - bytes.count else { return nil }
		return source.withUnsafeBytes { text in
			guard let base = text.baseAddress, let found = memmem(base + start, text.count - start, bytes, bytes.count) else { return nil }
			return UnsafeRawPointer(found) - base
		}
	}

	private static func lineEnd(_ source: [UInt8], from start: Int) -> Int {
		source[start...].firstIndex(of: UInt8(ascii: "\n")) ?? source.count
	}

	private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D }

	private static func isWord(_ byte: UInt8) -> Bool {
		byte == UInt8(ascii: "_") || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
			|| (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte | 0x20)
	}
}
