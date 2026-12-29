import Foundation

/// What is being written at the end of a text of HTML or CSS.
nonisolated enum WebPlace: Equatable {
	/// The ranges hold what is written of the name.
	case element(Range<Int>)
	/// After `</`, `open` is the element to close.
	case closing(Range<Int>, open: String?)
	case attribute(Range<Int>, element: String, present: Set<String>)
	case attributeValue(Range<Int>, element: String, attribute: String)
	case property(Range<Int>)
	case value(Range<Int>, property: String)
	/// Inside `var(`.
	case variable(Range<Int>)
	/// The class after a dot of a selector.
	case className(Range<Int>)
	/// With `@` or the colons.
	case rule(Range<Int>)
	case pseudo(Range<Int>)
	case selector(Range<Int>)

	var range: Range<Int> {
		switch self {
		case .element(let range), .closing(let range, _), .attribute(let range, _, _), .attributeValue(let range, _, _), .property(let range), .value(let range, _),
		     .variable(let range), .className(let range), .rule(let range), .pseudo(let range), .selector(let range): range
		}
	}

	// MARK: HTML

	/// `text` ends at the caret.
	static func markup(_ text: [UInt8], isLatte: Bool, voids: (String) -> Bool = { _ in false }) -> WebPlace? {
		var i = 0, open: [String] = []
		while i < text.count {
			if isLatte, text[i] == UInt8(ascii: "{"), let end = latteEnd(text, at: i) {
				if end == text.count, text.last != UInt8(ascii: "}") { return nil }
				i = end
				continue
			}
			guard text[i] == UInt8(ascii: "<") else {
				i += 1
				continue
			}
			if text[i...].starts(with: "<!--".utf8) {
				guard let end = LatteTemplate.find("-->", in: text, from: i) else { return nil }
				i = end + 3
				continue
			}
			let isClosing = i + 1 < text.count && text[i + 1] == UInt8(ascii: "/"), from = i + (isClosing ? 2 : 1)
			var end = from
			while end < text.count, isName(text[end]) { end += 1 }
			let name = String(decoding: text[from..<end], as: UTF8.self).lowercased()
			if end == text.count { return isClosing ? .closing(from..<end, open: open.last) : from < end ? .element(from..<end) : nil }
			i = end
			guard !name.isEmpty else { continue }
			if isClosing {
				if let match = open.lastIndex(of: name) { open.removeSubrange(match...) }
				continue
			}
			switch attributes(text, from: &i, element: name, isLatte: isLatte) {
			case .place(let place): return place
			case .closed: break
			case .open:
				if name == "script" || name == "style" {
					guard let end = LatteTemplate.find("</" + name, in: text, from: i) else { return name == "style" ? style(text, from: i) : nil }
					i = end
				}
				if !voids(name) { open.append(name) }
			}
		}
		return nil
	}

	private enum Tag { case place(WebPlace?), closed, open }

	private static func attributes(_ text: [UInt8], from i: inout Int, element: String, isLatte: Bool) -> Tag {
		var present: Set<String> = []
		while i < text.count {
			if text[i] == UInt8(ascii: ">") {
				i += 1
				return text[i - 2] == UInt8(ascii: "/") ? .closed : .open
			}
			if isLatte, text[i] == UInt8(ascii: "{"), let end = latteEnd(text, at: i) {
				if end == text.count, text.last != UInt8(ascii: "}") { return .place(nil) }
				i = end
				continue
			}
			guard !text[i].isASCIISpace, text[i] != UInt8(ascii: "/") else {
				i += 1
				continue
			}
			let start = i
			while i < text.count, !text[i].isASCIISpace, !"=>/\"'{".utf8.contains(text[i]) { i += 1 }
			let name = String(decoding: text[start..<i], as: UTF8.self)
			if i == text.count { return .place(.attribute(start..<i, element: element, present: present)) }
			guard i > start else {
				i += 1
				continue
			}
			present.insert(name)
			while i < text.count, text[i].isASCIISpace { i += 1 }
			guard i < text.count, text[i] == UInt8(ascii: "=") else { continue }
			i += 1
			while i < text.count, text[i].isASCIISpace { i += 1 }
			guard i < text.count else { return .place(nil) }
			let quote = text[i], isQuoted = quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'")
			if isQuoted { i += 1 }
			let from = i
			while i < text.count, isQuoted ? text[i] != quote : !text[i].isASCIISpace && text[i] != UInt8(ascii: ">") {
				if isLatte, !name.hasPrefix("n:"), text[i] == UInt8(ascii: "{"), let end = latteEnd(text, at: i) { i = end } else { i += 1 }
			}
			if i == text.count {
				let isPlain = text[from..<i].allSatisfy { isName($0) || "/.*+".utf8.contains($0) }
				return .place(isPlain && !name.hasPrefix("n:") ? .attributeValue(from..<i, element: element, attribute: name.lowercased()) : nil)
			}
			if isQuoted { i += 1 }
		}
		return .place(nil)
	}

	/// The end of a tag or comment of Latte, nil for a plain bracket.
	private static func latteEnd(_ text: [UInt8], at i: Int) -> Int? {
		if i + 1 < text.count, text[i + 1] == UInt8(ascii: "*") { return LatteTemplate.find("*}", in: text, from: i + 2).map { $0 + 2 } ?? text.count }
		if i + 1 == text.count { return text.count }
		guard LatteTemplate.opensTag(text, at: i) else { return nil }
		return LatteTemplate.tag(text, at: i)?.range.upperBound ?? text.count
	}

	private static func isName(_ byte: UInt8) -> Bool { StyleSheet.isName(byte) || byte == UInt8(ascii: ":") }

	// MARK: CSS

	/// What is written at the end of a style that starts at `start`. In SCSS `//` starts a comment.
	static func style(_ text: [UInt8], from start: Int = 0, lineComments: Bool = false) -> WebPlace? {
		var i = start, segment = start, colon: Int?, depth = 0, brackets: [Int] = []
		while i < text.count {
			switch text[i] {
			case UInt8(ascii: "/") where i + 1 < text.count && text[i + 1] == UInt8(ascii: "*"):
				guard let end = LatteTemplate.find("*/", in: text, from: i + 2) else { return nil }
				if text[segment..<i].allSatisfy(\.isASCIISpace) { segment = end + 2 }
				i = end + 2
				continue
			case UInt8(ascii: "/") where lineComments && brackets.isEmpty && i + 1 < text.count && text[i + 1] == UInt8(ascii: "/"):
				guard let end = text[i...].firstIndex(of: 0x0A) else { return nil }
				if text[segment..<i].allSatisfy(\.isASCIISpace) { segment = end }
				i = end
				continue
			case UInt8(ascii: "\""), UInt8(ascii: "'"):
				guard let end = text[(i + 1)...].firstIndex(where: { $0 == text[i] || $0 == 0x0A }) else { return nil }
				i = end
			case UInt8(ascii: "#") where i + 1 < text.count && text[i + 1] == UInt8(ascii: "{"):
				// `#{$name}` of SCSS is a part of a value or a name.
				guard let end = text[i...].firstIndex(of: UInt8(ascii: "}")) else { return nil }
				i = end
			case UInt8(ascii: "("): brackets.append(i)
			case UInt8(ascii: ")"): _ = brackets.popLast()
			case UInt8(ascii: "{"), UInt8(ascii: "}"), UInt8(ascii: ";"):
				if text[i] == UInt8(ascii: ";"), !brackets.isEmpty { break }
				if text[i] == UInt8(ascii: "{") { depth += 1 } else if text[i] == UInt8(ascii: "}") { depth = max(0, depth - 1) }
				(segment, colon, brackets) = (i + 1, nil, [])
			case UInt8(ascii: ":") where colon == nil && brackets.isEmpty: colon = i
			default: break
			}
			i += 1
		}
		var from = text.count
		while from > segment, StyleSheet.isName(text[from - 1]) { from -= 1 }
		let word = from..<text.count, before = from > segment ? text[from - 1] : 0
		let first = text[segment...].first { !$0.isASCIISpace }
		if let bracket = brackets.last {
			if text[segment..<bracket].reversed().starts(with: "rav".utf8) {
				return text[(bracket + 1)..<from].allSatisfy(\.isASCIISpace) ? .variable(word) : nil
			}
			// `linear-gradient(red`, not `url(x`.
			guard let colon, depth > 0, first != UInt8(ascii: "@"), !text[segment..<bracket].reversed().starts(with: "lru".utf8) else { return nil }
			return isValue(text, segment, colon) ? value(text, segment, colon, word, before) : nil
		}
		if before == UInt8(ascii: "@") { return .rule(from - 1..<text.count) }
		if first == UInt8(ascii: "@") { return nil }
		if let colon, depth > 0, isValue(text, segment, colon) { return value(text, segment, colon, word, before) }
		if before == UInt8(ascii: ".") { return .className(word) }
		if before == UInt8(ascii: ":") {
			let isDouble = from - 1 > segment && text[from - 2] == before
			return .pseudo(from - (isDouble ? 2 : 1)..<text.count)
		}
		if before == UInt8(ascii: "#") || before == UInt8(ascii: "$") || before == UInt8(ascii: "&") { return nil }
		if depth > 0, text[segment..<from].allSatisfy(\.isASCIISpace) { return .property(word) }
		return .selector(word)
	}

	private static func property(_ text: [UInt8], _ segment: Int, _ colon: Int) -> String {
		String(decoding: text[segment..<colon].filter { !$0.isASCIISpace }, as: UTF8.self).lowercased()
	}

	/// Not for the text before the colon of `a:hover`. A name with a dash first is a variable or a property of one browser.
	private static func isValue(_ text: [UInt8], _ segment: Int, _ colon: Int) -> Bool {
		let name = property(text, segment, colon)
		return name.hasPrefix("-") || name.hasPrefix("$") || WebNames.shared.properties[name] != nil
	}

	/// Nil for a number and for the name of a color or variable.
	private static func value(_ text: [UInt8], _ segment: Int, _ colon: Int, _ word: Range<Int>, _ before: UInt8) -> WebPlace? {
		let isNumber = text[word].first.map { (0x30...0x39).contains($0) } ?? false
		return isNumber || "#.$@%".utf8.contains(before) ? nil : .value(word, property: property(text, segment, colon))
	}

	/// Whether `var(--na` is written at the end of the text.
	static func isInVariable(_ text: [UInt8]) -> Bool {
		var end = text.count
		while end > 0, StyleSheet.isName(text[end - 1]) { end -= 1 }
		while end > 0, text[end - 1] == 0x20 { end -= 1 }
		return end > 3 && text[(end - 4)..<end].elementsEqual("var(".utf8)
	}

	/// Whether a value that HTML knows is written in quotes at the end of the text.
	static func isInKnownValue(_ text: [UInt8], isLatte: Bool) -> Bool {
		guard let start = text.indices.reversed().first(where: { text[$0] == UInt8(ascii: "<") && $0 + 1 < text.count && (0x61...0x7A).contains(text[$0 + 1] | 0x20) }),
		      case .attributeValue(_, let element, let attribute) = markup(Array(text[start...]), isLatte: isLatte) else { return false }
		return WebNames.shared.attributes(of: element).first { $0.name == attribute }?.values.isEmpty == false
	}

	// MARK: Variables

	/// `--accent: #fff` in a style, each with its value.
	static func variables(in text: [UInt8]) -> [(name: String, value: String)] {
		var found: [(name: String, value: String)] = [], at = 0
		while let start = LatteTemplate.find("--", in: text, from: at) {
			var end = start + 2
			while end < text.count, StyleSheet.isName(text[end]) { end += 1 }
			at = max(end, start + 2)
			var colon = end
			while colon < text.count, text[colon].isASCIISpace { colon += 1 }
			guard end > start + 2, colon < text.count, text[colon] == UInt8(ascii: ":"), startsDeclaration(text, at: start) else { continue }
			let last = text[colon...].firstIndex { ";}\n".utf8.contains($0) } ?? text.count
			found.append((String(decoding: text[start..<end], as: UTF8.self),
			              String(decoding: text[(colon + 1)..<last].prefix(60), as: UTF8.self).trimmingCharacters(in: .whitespaces)))
		}
		return found
	}

	/// Whether only spaces and comments are between the place and the end of what is before it.
	private static func startsDeclaration(_ text: [UInt8], at place: Int) -> Bool {
		var end = place
		while let last = text[..<end].lastIndex(where: { !$0.isASCIISpace }) {
			// A style made for production is one very long line.
			let near = max(0, last - 400), line = text[near..<last].lastIndex(of: 0x0A).map { $0 + 1 } ?? near
			// `// note`, not the address `https://`.
			if let comment = (line..<max(line, last)).first(where: { text[$0] == UInt8(ascii: "/") && text[$0 + 1] == text[$0] && ($0 == 0 || text[$0 - 1] != UInt8(ascii: ":")) }) {
				if text[comment..<place].contains(0x0A) {
					end = comment
					continue
				}
				return false
			}
			return "{;}".utf8.contains(text[last]) || text[last] == UInt8(ascii: "/") && last > 0 && text[last - 1] == UInt8(ascii: "*")
		}
		return true
	}
}
