import Foundation

/// A class written outside of styles.
nonisolated struct ClassName: Sendable, Equatable {
	enum Part: Sendable { case whole, start, end, middle }

	let text: String
	let range: Range<Int>
	/// `btn-` of `btn-{$type}` is only the start of a name.
	var part = Part.whole
	/// Written without quotes in an expression.
	var isBare = false
	/// `{ open }`, which is a variable too.
	var isShorthand = false
	/// A string such as `'.btn'` that nothing says is a selector.
	var isGuess = false

	func matches(_ name: String) -> Bool {
		switch part {
		case .whole: text == name
		// A letter or two would match anything.
		case .start: text.count > 2 && name.count > text.count && name.hasPrefix(text) && "-_".contains(text.last ?? " ")
		case .end: text.count > 2 && name.count > text.count && name.hasSuffix(text) && "-_".contains(text.first ?? " ")
		case .middle: false
		}
	}
}

/// Words of an attribute between the places that are known only when the page is made.
nonisolated enum ClassWords {
	enum Holes { case none, latte, template, php }

	private static let opening: Set<String> = ["if", "ifset", "foreach", "for", "while", "first", "last", "sep", "switch", "ifchanged"]
	private static let middle: Set<String> = ["else", "elseif", "elseifset", "case", "default"]

	static func names(_ source: [UInt8], in range: Range<Int>, holes: Holes = .none, joinedBefore: Bool = false, joinedAfter: Bool = false) -> [ClassName] {
		var found: [ClassName] = [], i = range.lowerBound, start: Int?, isJoined = joinedBefore, open: [Bool] = []
		func end(_ at: Int, joined: Bool) {
			guard let from = start else { return }
			start = nil
			found.append(ClassName(text: String(decoding: source[from..<at], as: UTF8.self), range: from..<at,
			                       part: isJoined ? (joined ? .middle : .end) : joined ? .start : .whole))
		}
		func isText(_ at: Int) -> Bool { at < range.upperBound && !source[at].isASCIISpace }
		while i < range.upperBound {
			if source[i].isASCIISpace {
				end(i, joined: false)
				isJoined = false
				i += 1
				continue
			}
			if let hole = hole(source, at: i, in: range, holes) {
				let next = hole.end
				if let tag = hole.tag, tag.closing || opening.contains(tag.name) || middle.contains(tag.name) {
					if tag.closing {
						end(i, joined: isText(next))
						_ = open.popLast()
					} else if middle.contains(tag.name) {
						end(i, joined: false)
						isJoined = open.last ?? false
					} else {
						let hadWord = start != nil
						end(i, joined: isText(next))
						isJoined = (hadWord || isJoined) && isText(next)
						open.append(isJoined)
					}
				} else {
					let hadWord = start != nil, continues = isText(next) || next >= range.upperBound && joinedAfter
					end(i, joined: true)
					if let inner = hole.expression {
						for name in ClassExpression(source, in: inner, language: holes == .template ? .script : .latte).names {
							found.append(ClassName(text: name.text, range: name.range, part: name.part == .whole
								? (hadWord || isJoined ? (continues ? .middle : .end) : continues ? .start : .whole) : name.part))
						}
					}
					isJoined = true
				}
				i = next
				continue
			}
			if start == nil { start = i }
			i += 1
		}
		end(range.upperBound, joined: joinedAfter)
		return found.filter { !$0.range.isEmpty }
	}

	private static func hole(_ source: [UInt8], at i: Int, in range: Range<Int>, _ holes: Holes) -> (end: Int, tag: LatteTemplate.Tag?, expression: Range<Int>?)? {
		let next = i + 1 < range.upperBound ? source[i + 1] : 0
		switch holes {
		case .none: return nil
		case .latte:
			guard source[i] == UInt8(ascii: "{") else { return nil }
			if next == UInt8(ascii: "*") { return (LatteTemplate.find("*}", in: source, from: i + 2).map { $0 + 2 } ?? range.upperBound, nil, nil) }
			guard LatteTemplate.opensTag(source, at: i) else { return nil }
			// One being written has no end.
			guard let tag = LatteTemplate.tag(source, at: i) else { return (range.upperBound, nil, i + 1..<range.upperBound) }
			return (min(tag.range.upperBound, range.upperBound), tag, tag.name == "=" ? tag.arguments : nil)
		case .template:
			guard source[i] == UInt8(ascii: "$"), next == UInt8(ascii: "{") else { return nil }
			let end = close(source, from: i + 2, to: range.upperBound)
			return (min(end + 1, range.upperBound), nil, i + 2..<end)
		case .php:
			if source[i] == UInt8(ascii: "{"), next == UInt8(ascii: "$") { return (min(close(source, from: i + 1, to: range.upperBound) + 1, range.upperBound), nil, nil) }
			if source[i] == UInt8(ascii: "<"), next == UInt8(ascii: "?") {
				return (LatteTemplate.find("?>", in: source, from: i).map { min($0 + 2, range.upperBound) } ?? range.upperBound, nil, nil)
			}
			// `class="btn ' . $type . '"` in a string with single quotes, and the same with double ones.
			if source[i] == UInt8(ascii: "'") || source[i] == UInt8(ascii: "\"") {
				return (source[(i + 1)..<range.upperBound].firstIndex(of: source[i]).map { $0 + 1 } ?? range.upperBound, nil, nil)
			}
			guard source[i] == UInt8(ascii: "$"), PHPCompletion.isWord(next) else { return nil }
			var end = i + 1
			while end < range.upperBound, PHPCompletion.isWord(source[end]) { end += 1 }
			return (end, nil, nil)
		}
	}

	private static func close(_ source: [UInt8], from start: Int, to limit: Int) -> Int {
		var depth = 0, i = start
		while i < limit {
			if source[i] == UInt8(ascii: "{") { depth += 1 }
			if source[i] == UInt8(ascii: "}") {
				if depth == 0 { return i }
				depth -= 1
			}
			i += 1
		}
		return limit
	}
}

/// The classes named in a page, template, component, script or PHP file.
nonisolated struct ClassNames {
	enum Kind {
		case html, latte, vue, script, php

		init?(path: String) {
			switch (path as NSString).pathExtension.lowercased() {
			case "latte": self = .latte
			case "vue": self = .vue
			case "html", "htm": self = .html
			case "js", "mjs", "cjs", "ts", "mts", "jsx", "tsx": self = .script
			default:
				guard PHPAutoload.isPHP(path) else { return nil }
				self = .php
			}
		}

		init?(language: SyntaxLanguage) {
			switch language.name {
			case SyntaxLanguage.latte.name: self = .latte
			case SyntaxLanguage.vue.name: self = .vue
			case SyntaxLanguage.html.name: self = .html
			case SyntaxLanguage.javascript.name: self = .script
			case SyntaxLanguage.php.name: self = .php
			default: return nil
			}
		}
	}

	private(set) var names: [ClassName] = []
	private let source: [UInt8]
	private let kind: Kind

	init(_ source: [UInt8], kind: Kind) {
		self.source = source
		self.kind = kind
		switch kind {
		case .html, .latte, .vue: markup()
		case .script: script(0..<source.count)
		case .php: php()
		}
	}

	/// The class up to the caret, nil where none is written.
	static func written(at caret: Int, in source: [UInt8], kind: Kind) -> (range: Range<Int>, isBare: Bool)? {
		// Only the element or tag around the caret is read, as this runs on every key.
		let limit = max(0, caret - 4096), mark = Array("zq9".utf8)
		var starts: [Int] = [], i = caret - 1
		while i >= limit, starts.count < 4 {
			let next = i + 1 < source.count ? source[i + 1] : 0
			if kind != .script, source[i] == UInt8(ascii: "<"), next | 0x20 >= 0x61, next | 0x20 <= 0x7A { starts.append(i) }
			if kind == .latte, source[i] == UInt8(ascii: "{"), i + 1 < caret, LatteTemplate.opensTag(source, at: i) { starts.append(i) }
			i -= 1
		}
		if kind == .script || kind == .php {
			starts = [source[limit..<caret].lastIndex(of: 0x0A).map { $0 + 1 } ?? limit]
		} else if kind == .vue, !starts.contains(where: { written(from: $0, to: caret, source, mark, kind) != nil }) {
			let line = source[limit..<caret].lastIndex(of: 0x0A).map { $0 + 1 } ?? limit
			return written(from: line, to: caret, source, mark, .script)
		}
		for start in starts { if let found = written(from: start, to: caret, source, mark, kind) { return found } }
		return nil
	}

	private static func written(from start: Int, to caret: Int, _ source: [UInt8], _ mark: [UInt8], _ kind: Kind) -> (range: Range<Int>, isBare: Bool)? {
		let text = Array(source[start..<caret]) + mark
		guard let last = ClassNames(text, kind: kind).names.last(where: { $0.range.upperBound == text.count }), last.part == .whole else { return nil }
		return (start + last.range.lowerBound..<caret, last.isBare)
	}

	// MARK: Markup

	private mutating func markup() {
		var i = 0
		while let at = source[i...].firstIndex(where: { $0 == UInt8(ascii: "<") || $0 == UInt8(ascii: "{") }) {
			i = at + 1
			guard i < source.count else { return }
			if source[at] == UInt8(ascii: "{") {
				if kind == .latte { i = tag(at) ?? i }
			} else if source[at...].starts(with: "<!--".utf8) {
				i = LatteTemplate.find("-->", in: source, from: i) ?? source.count
			} else if Self.isLetter(source[i]) {
				i = element(at)
			}
		}
	}

	/// Reads a tag or comment of Latte and returns its end, nil when it is none.
	private mutating func tag(_ start: Int) -> Int? {
		if source[start + 1] == UInt8(ascii: "*") { return LatteTemplate.find("*}", in: source, from: start + 2).map { $0 + 2 } ?? source.count }
		guard LatteTemplate.opensTag(source, at: start) else { return nil }
		let tag = LatteTemplate.tag(source, at: start), arguments = tag?.arguments ?? start + 1..<source.count
		argument(in: arguments)
		return tag?.range.upperBound ?? source.count
	}

	/// `{input name, class => 'form-control'}` and `class: 'x'`
	private mutating func argument(in range: Range<Int>) {
		var i = range.lowerBound
		while let at = source[i..<range.upperBound].firstRange(of: Array("class".utf8)) {
			i = at.upperBound
			guard at.lowerBound > 0, source[at.lowerBound - 1].isASCIISpace || "'\",[(".utf8.contains(source[at.lowerBound - 1]) else { continue }
			var from = i
			while from < range.upperBound, source[from].isASCIISpace || source[from] == UInt8(ascii: "'") || source[from] == UInt8(ascii: "\"") { from += 1 }
			if source[from..<range.upperBound].starts(with: "=>".utf8) { from += 2 } else if from < range.upperBound, source[from] == UInt8(ascii: ":"),
				from + 1 >= range.upperBound || source[from + 1] != UInt8(ascii: ":") { from += 1 } else { continue }
			let end = Self.argumentEnd(source, from: from, to: range.upperBound)
			names += ClassExpression(source, in: from..<end, language: .latte, bare: true).names
			i = end
		}
	}

	private static func argumentEnd(_ source: [UInt8], from start: Int, to limit: Int) -> Int {
		var i = start, depth = 0
		while i < limit {
			switch source[i] {
			case UInt8(ascii: "'"), UInt8(ascii: "\""):
				let quote = source[i]
				i += 1
				while i < limit, source[i] != quote { i += source[i] == UInt8(ascii: "\\") ? 2 : 1 }
			case UInt8(ascii: "("), UInt8(ascii: "["): depth += 1
			case UInt8(ascii: ")"), UInt8(ascii: "]"):
				if depth == 0 { return i }
				depth -= 1
			case UInt8(ascii: ",") where depth == 0: return i
			default: break
			}
			i += 1
		}
		return min(i, limit)
	}

	private mutating func element(_ start: Int) -> Int {
		var i = start + 1
		while i < source.count, StyleSheet.isName(source[i]) || source[i] == UInt8(ascii: ":") || source[i] == UInt8(ascii: ".") { i += 1 }
		let element = String(decoding: source[start + 1..<i], as: UTF8.self).lowercased()
		while i < source.count, source[i] != UInt8(ascii: ">") {
			if kind == .latte, source[i] == UInt8(ascii: "{"), i + 1 < source.count, let end = tag(i) {
				i = end
				continue
			}
			guard !source[i].isASCIISpace, source[i] != UInt8(ascii: "/") else {
				i += 1
				continue
			}
			let name = i
			while i < source.count, !source[i].isASCIISpace, !"=>\"'".utf8.contains(source[i]), kind != .latte || source[i] != UInt8(ascii: "{") { i += 1 }
			guard i > name else {
				i += 1
				continue
			}
			let attribute = String(decoding: source[name..<i], as: UTF8.self)
			var equals = i
			while equals < source.count, source[equals].isASCIISpace { equals += 1 }
			guard equals < source.count, source[equals] == UInt8(ascii: "=") else { continue }
			i = equals + 1
			while i < source.count, source[i].isASCIISpace { i += 1 }
			guard i < source.count else { break }
			i = value(of: attribute, at: i)
		}
		i = min(i + 1, source.count)
		guard element == "script" || element == "style" else { return i }
		let end = LatteTemplate.find("</" + element, in: source, from: i) ?? source.count
		if element == "script" { script(i..<end) }
		return end
	}

	/// Reads the value of an attribute and returns its end.
	private mutating func value(of attribute: String, at start: Int) -> Int {
		let quote = source[start], isQuoted = quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'")
		var i = isQuoted ? start + 1 : start
		let from = i
		while i < source.count, isQuoted ? source[i] != quote : !source[i].isASCIISpace && source[i] != UInt8(ascii: ">") {
			// Quotes inside a tag do not end the value.
			if kind == .latte, source[i] == UInt8(ascii: "{"), !attribute.hasPrefix("n:"), i + 1 < source.count, LatteTemplate.opensTag(source, at: i) {
				i = LatteTemplate.tag(source, at: i)?.range.upperBound ?? source.count
			} else {
				i += 1
			}
		}
		let range = from..<i, end = isQuoted ? min(i + 1, source.count) : i
		switch attribute {
		case "class", "className": names += ClassWords.names(source, in: range, holes: kind == .latte ? .latte : .none)
		case "n:class" where kind == .latte: names += ClassExpression(source, in: range, language: .latte, bare: true).names
		case ":class", "v-bind:class":
			if kind == .vue { names += ClassExpression(source, in: range, language: .script).names }
		default:
			if kind == .vue, attribute.hasSuffix("-class") {
				names += attribute.hasPrefix(":") ? ClassExpression(source, in: range, language: .script).names : ClassWords.names(source, in: range)
			} else if kind == .latte, attribute.hasPrefix("n:") {
				argument(in: range)
			}
		}
		return end
	}

	private static func isLetter(_ byte: UInt8) -> Bool { (0x61...0x7A).contains(byte | 0x20) }

	// MARK: Scripts

	private static let listed: Set<String> = ["addClass", "removeClass", "toggleClass", "hasClass", "getElementsByClassName"]
	private static let ofList: Set<String> = ["add", "remove", "toggle", "replace", "contains"]
	private static let asking: Set<String> = ["querySelector", "querySelectorAll", "closest", "matches", "$", "jQuery", "find", "is", "filter", "not", "children", "parents", "siblings"]

	private mutating func script(_ range: Range<Int>) {
		let lexer = JSLexer()
		var state = LexState.start, start = range.lowerBound
		while start < range.upperBound {
			let end = source[start..<range.upperBound].firstIndex(of: 0x0A) ?? range.upperBound
			var tokens: [Token] = []
			lexer.lex(source[start..<end], state: &state, tokens: &tokens)
			for token in tokens where token.kind == .string && token.length > 1 {
				let at = start + token.start, quote = source[at]
				guard quote == UInt8(ascii: "'") || quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "`") else { continue }
				let isClosed = source[start + token.end - 1] == quote
				string(at + 1..<start + token.end - (isClosed ? 1 : 0), line: start)
			}
			start = end + 1
		}
	}

	private mutating func string(_ range: Range<Int>, line: Int) {
		var i = range.lowerBound - 2
		while i >= line, source[i].isASCIISpace { i -= 1 }
		if i >= line, source[i] == UInt8(ascii: "=") {
			// Not `==`.
			guard i > line, !"=!<>".utf8.contains(source[i - 1]) else { return }
			let before = source[line..<i].last { !$0.isASCIISpace } == nil ? "" : word(endingAt: i, line)
			if before == "className" { names += ClassWords.names(source, in: range) }
			return
		}
		let call = call(before: i, line), method = call.map { word(endingAt: $0, line) } ?? ""
		if let call, Self.listed.contains(method) || Self.ofList.contains(method) && isOfList(call, line) {
			if i >= line, !"=<>".utf8.contains(source[i]) { names += ClassWords.names(source, in: range) }
		} else if let call, method.hasSuffix("ttribute"), source[call..<range.lowerBound - 1].containsText("class") {
			names += ClassWords.names(source, in: range)
		} else if Self.asks(method) || source[range].first == UInt8(ascii: ".") {
			selector(range, isCertain: Self.asks(method))
		}
	}

	/// Projects have short names of their own, as `qsa('.x')`.
	private static func asks(_ method: String) -> Bool {
		if asking.contains(method) { return true }
		let name = method.lowercased()
		return name.hasPrefix("qs") || name.contains("query") || name.contains("selector")
	}

	/// The bracket of the call that the place is in, on the same line.
	private func call(before index: Int, _ line: Int) -> Int? {
		var depth = 0, i = index
		while i >= line {
			if source[i] == UInt8(ascii: ")") { depth += 1 }
			if source[i] == UInt8(ascii: "(") {
				if depth == 0 { return i }
				depth -= 1
			}
			i -= 1
		}
		return nil
	}

	/// `classList.add(`
	private func isOfList(_ call: Int, _ line: Int) -> Bool {
		guard let dot = source[line..<call].lastIndex(of: UInt8(ascii: ".")) else { return false }
		return word(endingAt: dot, line) == "classList"
	}

	private func word(endingAt end: Int, _ line: Int) -> String {
		var to = end
		while to > line, source[to - 1].isASCIISpace { to -= 1 }
		// `querySelector<HTMLElement>(`
		if to > line, source[to - 1] == UInt8(ascii: ">"), let open = source[line..<to].lastIndex(of: UInt8(ascii: "<")) { to = open }
		var from = to
		while from > line, PHPCompletion.isWord(source[from - 1]) || source[from - 1] == UInt8(ascii: "$") { from -= 1 }
		return String(decoding: source[from..<to], as: UTF8.self)
	}

	private mutating func selector(_ range: Range<Int>, isCertain: Bool) {
		// `./file.js` and `.env` in other strings are no selectors.
		guard isCertain || source[range].allSatisfy({ StyleSheet.isName($0) || ". >+~,:#()[]=\"*".utf8.contains($0) }) else { return }
		var i = range.lowerBound, depth = 0
		while i < range.upperBound {
			if source[i] == UInt8(ascii: "[") { depth += 1 }
			if source[i] == UInt8(ascii: "]") { depth -= 1 }
			let end = StyleSheet.nameEnd(source, from: i + 1, to: range.upperBound)
			if source[i] == UInt8(ascii: "."), depth == 0, end > i + 1 {
				let isStart = end + 1 < range.upperBound && source[end] == UInt8(ascii: "$") && source[end + 1] == UInt8(ascii: "{")
				names.append(ClassName(text: String(decoding: source[(i + 1)..<end], as: UTF8.self), range: i + 1..<end, part: isStart ? .start : .whole, isGuess: !isCertain))
				i = end
			} else {
				i += 1
			}
		}
	}

	// MARK: PHP

	/// Pages in PHP, HTML in its strings and the classes given to elements and fields.
	private mutating func php() {
		var i = 0
		while let at = LatteTemplate.find("class", in: source, from: i) {
			i = at + 5
			guard i < source.count, at > 0 else { continue }
			let before = source[at - 1]
			if source[i] == UInt8(ascii: "="), before.isASCIISpace, i + 1 < source.count {
				let isEscaped = source[i + 1] == UInt8(ascii: "\\"), open = i + (isEscaped ? 2 : 1)
				guard open < source.count, source[open] == UInt8(ascii: "\"") || source[open] == UInt8(ascii: "'") else {
					// `Html::el('a class=btn')`
					var end = i + 1
					while end < source.count, StyleSheet.isName(source[end]) { end += 1 }
					names += ClassWords.names(source, in: i + 1..<end)
					continue
				}
				guard let end = source[(open + 1)...].firstIndex(of: source[open]) else { continue }
				names += ClassWords.names(source, in: open + 1..<max(open + 1, isEscaped ? end - 1 : end), holes: .php)
				i = end
			} else if before == UInt8(ascii: "'") || before == UInt8(ascii: "\""), source[i] == before {
				var from = i + 1
				while from < source.count, source[from].isASCIISpace { from += 1 }
				if source[from...].starts(with: "=>".utf8) { from += 2 } else if from < source.count, source[from] == UInt8(ascii: ",") { from += 1 } else { continue }
				value(from)
			} else if source[i] == UInt8(ascii: "("), before == UInt8(ascii: ">") { // ->class(
				value(i + 1)
			}
		}
		i = 0
		while let at = LatteTemplate.find("->addClass(", in: source, from: i) {
			i = at + 11
			value(i)
		}
	}

	private mutating func value(_ start: Int) {
		let end = Self.argumentEnd(source, from: start, to: min(source.count, start + 2000))
		// The end of a statement, when the brackets do not match.
		let limit = source[start..<end].firstIndex(of: UInt8(ascii: ";")) ?? end
		names += ClassExpression(source, in: start..<limit, language: .latte).names
	}
}

nonisolated private extension ArraySlice<UInt8> {
	func containsText(_ text: String) -> Bool { firstRange(of: Array(text.utf8)) != nil }
}
