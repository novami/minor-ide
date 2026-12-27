/// The declarations of JavaScript, TypeScript and the script of a Vue component, read without a language server.
/// Functions keep the functions inside them, other code in bodies is left out.
nonisolated struct ScriptOutline {
	typealias Item = FileOutline.Item

	private static let modifiers: Set<String> = [
		"public", "private", "protected", "static", "readonly", "async", "get", "set", "override", "abstract", "declare", "accessor",
	]
	private static let suites: Set<String> = ["describe", "suite"], tests: Set<String> = ["it", "test"]
	/// Deeper ones are not listed.
	private static let maxDepth = 8

	private let source: [UInt8]
	/// The source with comments and the texts of strings blanked out.
	private let code: [UInt8]
	/// The closing bracket of every opening one that has it.
	private var ends: [Int: Int] = [:]
	private let isTest: Bool

	/// `isTest`: the calls of `describe()` and `it()` are listed too.
	static func items(_ source: [UInt8], isTest: Bool = false) -> [Item] {
		let outline = ScriptOutline(source, isTest: isTest)
		return outline.statements(0..<source.count, depth: 0)
	}

	/// The declarations of all `<script>` elements.
	static func vue(_ source: [UInt8]) -> [Item] {
		var items: [Item] = [], at = 0
		while let open = source[at...].firstRange(of: Array("<script".utf8)) {
			at = open.upperBound
			guard open.lowerBound == 0 || source[open.lowerBound - 1] == UInt8(ascii: "\n"),
			      let start = source[at...].firstIndex(of: UInt8(ascii: ">")) else { continue }
			let end = source[start...].firstRange(of: Array("</script".utf8))?.lowerBound ?? source.count
			// Blank text before it keeps the offsets.
			let script = [UInt8](repeating: 0x20, count: start + 1) + source[(start + 1)..<end]
			items += Self.items(script)
			at = end
		}
		return items
	}

	private init(_ source: [UInt8], isTest: Bool) {
		self.source = source
		self.isTest = isTest
		code = JSTests.masked(source)
		var open: [(at: Int, close: UInt8)] = []
		for (i, byte) in code.enumerated() {
			switch byte {
			case UInt8(ascii: "("): open.append((i, UInt8(ascii: ")")))
			case UInt8(ascii: "["): open.append((i, UInt8(ascii: "]")))
			case UInt8(ascii: "{"): open.append((i, UInt8(ascii: "}")))
			case UInt8(ascii: ")"), UInt8(ascii: "]"), UInt8(ascii: "}"):
				// One without its counterpart is skipped, as in code being written.
				guard let match = open.lastIndex(where: { $0.close == byte }) else { continue }
				ends[open[match].at] = i
				open.removeSubrange(match...)
			default: break
			}
		}
	}

	// MARK: Reading

	private func byte(_ at: Int, _ end: Int) -> UInt8 { at < end ? code[at] : 0 }

	private func isName(_ byte: UInt8) -> Bool { PHPCompletion.isWord(byte) || byte == UInt8(ascii: "$") }

	private func skipSpaces(_ start: Int, _ end: Int) -> Int {
		var at = start
		while at < end, code[at].isASCIISpace { at += 1 }
		return at
	}

	private func word(_ start: Int, _ end: Int) -> Range<Int> {
		var at = start
		if byte(at, end) == UInt8(ascii: "#") { at += 1 }
		while at < end, isName(code[at]) { at += 1 }
		return start..<at
	}

	private func text(_ range: Range<Int>) -> String { String(decoding: source[range], as: UTF8.self) }

	/// Behind the bracket opened at the place.
	private func skipGroup(_ at: Int, _ end: Int) -> Int { min((ends[at] ?? end) + 1, end) }

	private func isOpen(_ byte: UInt8) -> Bool { [UInt8(ascii: "("), UInt8(ascii: "["), UInt8(ascii: "{")].contains(byte) }

	/// Behind `<T, U extends V<T>>` when it is there.
	private func skipGenerics(_ start: Int, _ end: Int) -> Int {
		guard byte(start, end) == UInt8(ascii: "<") else { return start }
		var at = start, level = 0
		while at < end {
			let byte = code[at]
			if isOpen(byte) { at = skipGroup(at, end); continue }
			// Not generics after all.
			if ";)]}".utf8.contains(byte) { return end }
			if byte == UInt8(ascii: "<") { level += 1 }
			if byte == UInt8(ascii: ">"), code[at - 1] != UInt8(ascii: "=") { level -= 1 }
			at += 1
			if level == 0 { return at }
		}
		return end
	}

	/// The next of the bytes outside of brackets.
	private func find(_ bytes: String, _ start: Int, _ end: Int) -> Int? {
		var at = start
		while at < end {
			if bytes.utf8.contains(code[at]) { return at }
			at = isOpen(code[at]) ? skipGroup(at, end) : at + 1
		}
		return nil
	}

	/// The next of the bytes outside of brackets and `<…>`.
	private func findBehindType(_ bytes: String, _ start: Int, _ end: Int) -> Int? {
		var at = start
		while at < end {
			if bytes.utf8.contains(code[at]) { return at }
			at = code[at] == UInt8(ascii: "<") ? skipGenerics(at, end) : isOpen(code[at]) ? skipGroup(at, end) : at + 1
		}
		return nil
	}

	/// Behind the types of a call or cast in a value, as `new Map<string, number>()`, nil for a comparison.
	private func skipArguments(_ at: Int, _ end: Int) -> Int? {
		guard code[at] == UInt8(ascii: "<"), at > 0, isName(code[at - 1]), !self.byte(at + 1, end).isASCIISpace else { return nil }
		let close = skipGenerics(at, end)
		guard code[close - 1] == UInt8(ascii: ">"), close == end || code[close] == 0x0A || "()],;.".utf8.contains(code[close]) else { return nil }
		return close
	}

	/// The end of a type or value: `;`, `,` or a line that nothing continues.
	private func endOfValue(_ start: Int, _ end: Int, isType: Bool = false) -> Int {
		var at = start, last = UInt8(ascii: "="), isDue = true
		while at < end {
			let byte = code[at]
			if byte == UInt8(ascii: ";") || byte == UInt8(ascii: ",") { return at }
			if byte == 0x0A {
				let next = skipSpaces(at, end)
				// A template over more lines, whose text is blanked out from the start of the line.
				if next < end, code[next] == JSTests.string && code[next - 1] == 0x0A && !"'\"".utf8.contains(source[next]) || source[next...].starts(with: "${".utf8) {
					at = next
					continue
				}
				// `i++` is complete.
				if next == end || !(isDue && "=|&?:+-*,.<(".utf8.contains(last)) && !"=|&?:+*.".utf8.contains(code[next]) { return at }
				at = next
				continue
			}
			if !byte.isASCIISpace {
				isDue = !(byte == last && "+-".utf8.contains(byte))
				last = byte
			}
			if isOpen(byte) || isType && byte == UInt8(ascii: "<") {
				at = isOpen(byte) ? skipGroup(at, end) : skipGenerics(at, end)
				last = UInt8(ascii: ")")
			} else if let close = skipArguments(at, end) {
				at = close
				last = UInt8(ascii: ")")
			} else {
				at += 1
			}
		}
		return end
	}

	/// Behind a type that a body may follow, as in `(): { a: string } {`.
	private func skipType(_ start: Int, _ end: Int) -> Int {
		var at = start, isDue = true
		while at < end {
			let byte = code[at]
			if byte.isASCIISpace { at += 1; continue }
			if byte == UInt8(ascii: "{"), !isDue { return at }
			if byte == UInt8(ascii: ";") || byte == UInt8(ascii: "}") { return at }
			if byte == UInt8(ascii: "=") {
				// `=>` of a type of function, never of the arrow itself.
				guard self.byte(at + 1, end) == UInt8(ascii: ">") else { return at }
				at += 2
				isDue = true
			} else if byte == UInt8(ascii: "<") {
				at = skipGenerics(at, end)
				isDue = false
			} else if isOpen(byte) {
				at = skipGroup(at, end)
				isDue = false
			} else {
				isDue = byte == UInt8(ascii: "|") || byte == UInt8(ascii: "&") || byte == UInt8(ascii: ":")
				at += 1
			}
		}
		return end
	}

	/// The body of a function whose parameters or generics start at the place, and where the function ends.
	private func function(_ start: Int, _ end: Int) -> (body: Range<Int>?, end: Int)? {
		var at = skipSpaces(skipGenerics(start, end), end)
		guard byte(at, end) == UInt8(ascii: "(") else { return nil }
		at = skipGroup(at, end)
		var next = skipSpaces(at, end)
		if byte(next, end) == UInt8(ascii: ":") {
			// Without a body the type ends with its line.
			let line = endOfValue(next + 1, end, isType: true)
			next = skipType(next + 1, end)
			if next > line { return (nil, line) }
			at = next
		}
		guard byte(next, end) == UInt8(ascii: "{") else { return (nil, at) }
		let close = skipGroup(next, end)
		return ((next + 1)..<max(next + 1, close - 1), close)
	}

	/// What a value that is a function has inside, nil for another value.
	private func functionValue(_ start: Int, _ end: Int) -> (body: Range<Int>?, end: Int)? {
		var at = skipSpaces(start, end), name = word(at, end)
		if text(name) == "async" {
			at = skipSpaces(name.upperBound, end)
			name = word(at, end)
		}
		if text(name) == "function" {
			at = skipSpaces(name.upperBound, end)
			if byte(at, end) == UInt8(ascii: "*") { at = skipSpaces(at + 1, end) }
			return function(word(at, end).upperBound, end)
		}
		if !name.isEmpty {
			at = name.upperBound
		} else {
			at = skipSpaces(skipGenerics(at, end), end)
			guard byte(at, end) == UInt8(ascii: "(") else { return nil }
			at = skipGroup(at, end)
			let colon = skipSpaces(at, end)
			if byte(colon, end) == UInt8(ascii: ":") {
				guard let arrow = findBehindType("=;,", colon + 1, end) else { return nil }
				at = arrow
			}
		}
		at = skipSpaces(at, end)
		guard byte(at, end) == UInt8(ascii: "="), byte(at + 1, end) == UInt8(ascii: ">") else { return nil }
		at = skipSpaces(at + 2, end)
		guard byte(at, end) == UInt8(ascii: "{") else { return (nil, endOfValue(at, end)) }
		let close = skipGroup(at, end)
		return ((at + 1)..<max(at + 1, close - 1), close)
	}

	/// Functions in an object, or in the objects and functions given to a call: `defineStore('x', { actions: { … } })`.
	private func inside(value start: Int, _ end: Int, depth: Int) -> [Item] {
		guard depth < Self.maxDepth else { return [] }
		let at = skipSpaces(start, end)
		if byte(at, end) == UInt8(ascii: "{") { return members((at + 1)..<max(at + 1, skipGroup(at, end) - 1), depth: depth, isObject: true) }
		var name = word(at, end)
		guard !name.isEmpty else { return [] }
		while byte(name.upperBound, end) == UInt8(ascii: ".") {
			let next = word(name.upperBound + 1, end)
			guard !next.isEmpty else { return [] }
			name = next
		}
		let open = skipGenerics(name.upperBound, end)
		guard byte(open, end) == UInt8(ascii: "(") else { return [] }
		let close = max(open + 1, skipGroup(open, end) - 1)
		var items: [Item] = [], argument = open + 1
		while argument < close {
			if let function = functionValue(argument, close) {
				if let body = function.body { items += statements(body, depth: depth + 1) }
			} else if byte(skipSpaces(argument, close), close) == UInt8(ascii: "{") {
				items += inside(value: argument, close, depth: depth + 1)
			}
			argument = (find(",", argument, close) ?? close) + 1
		}
		return items
	}

	// MARK: Declarations

	private func add(_ item: Item, to items: inout [Item]) {
		// Overloads and a setter after its getter: the last one has the body.
		if let last = items.last, last.name == item.name, last.kind == item.kind, last.children.isEmpty { items.removeLast() }
		items.append(item)
	}

	private func statements(_ range: Range<Int>, depth: Int) -> [Item] {
		guard depth < Self.maxDepth else { return [] }
		var items: [Item] = [], at = range.lowerBound
		let end = range.upperBound
		/// The last byte before the word that is not a space, a word before it counts as `a`.
		var previous: UInt8 = 0
		while at < end {
			let byte = code[at]
			if byte.isASCIISpace { at += 1; continue }
			if isOpen(byte) {
				at = skipGroup(at, end)
				previous = UInt8(ascii: ")")
				continue
			}
			let name = word(at, end)
			guard !name.isEmpty else {
				at += 1
				previous = byte
				continue
			}
			let isValue = "=.(,?:&|+".utf8.contains(previous)
			at = name.upperBound
			// `as const`
			previous = text(name) == "as" ? UInt8(ascii: "=") : UInt8(ascii: "a")
			guard !isValue else { continue }
			at = declaration(text(name), name, end, depth: depth, &items) ?? at
		}
		return items
	}

	/// Reads the declaration that the word starts, nil when it starts none. Returns where to go on.
	private func declaration(_ keyword: String, _ place: Range<Int>, _ end: Int, depth: Int, _ items: inout [Item]) -> Int? {
		var at = skipSpaces(place.upperBound, end)
		func named(_ start: Int) -> Range<Int>? {
			let name = word(start, end)
			return name.isEmpty ? nil : name
		}
		switch keyword {
		case "function":
			if byte(at, end) == UInt8(ascii: "*") { at = skipSpaces(at + 1, end) }
			// `export default function () {}`
			let name = named(at)
			guard name != nil || isDefault(place), let function = function(name?.upperBound ?? at, end) else { return nil }
			add(Item(name: name.map(text) ?? "default", kind: .function, range: name ?? place, children: function.body.map { statements($0, depth: depth + 1) } ?? []), to: &items)
			return function.end
		case "class", "interface":
			let name = named(at).flatMap { ["extends", "implements"].contains(text($0)) ? nil : $0 }
			guard name != nil || keyword == "class" && isDefault(place), let open = findBehindType("{;=", name?.upperBound ?? at, end), code[open] == UInt8(ascii: "{") else { return nil }
			let close = skipGroup(open, end)
			add(Item(name: name.map(text) ?? "default", kind: .type, range: name ?? place, children: members((open + 1)..<max(open + 1, close - 1), depth: depth + 1)), to: &items)
			return close
		case "enum":
			guard let name = named(at), let open = find("{;=", name.upperBound, end), code[open] == UInt8(ascii: "{") else { return nil }
			let close = skipGroup(open, end)
			add(Item(name: text(name), kind: .type, range: name, children: cases((open + 1)..<max(open + 1, close - 1))), to: &items)
			return close
		case "namespace", "module":
			guard var name = named(at) else { return nil }
			while byte(name.upperBound, end) == UInt8(ascii: "."), let next = named(name.upperBound + 1) { name = name.lowerBound..<next.upperBound }
			let open = skipSpaces(name.upperBound, end)
			guard byte(open, end) == UInt8(ascii: "{") else { return nil }
			let close = skipGroup(open, end)
			add(Item(name: text(name), kind: .type, range: name, children: statements((open + 1)..<max(open + 1, close - 1), depth: depth + 1)), to: &items)
			return close
		case "type":
			guard let name = named(at) else { return nil }
			let equals = skipSpaces(skipGenerics(skipSpaces(name.upperBound, end), end), end)
			guard byte(equals, end) == UInt8(ascii: "=") else { return nil }
			let open = skipSpaces(equals + 1, end)
			let children = byte(open, end) == UInt8(ascii: "{") ? members((open + 1)..<max(open + 1, skipGroup(open, end) - 1), depth: depth + 1) : []
			add(Item(name: text(name), kind: .type, range: name, children: children), to: &items)
			return endOfValue(equals + 1, end, isType: true)
		case "const", "let", "var":
			return variables(at, end, isConstant: keyword == "const", depth: depth, &items)
		case "default":
			let children = inside(value: at, end, depth: depth + 1)
			if !children.isEmpty {
				items.append(Item(name: "default", kind: .type, range: place, children: children))
				return endOfValue(at, end)
			}
			guard let function = functionValue(at, end), text(word(at, end)) != "function" else { return nil }
			if text(word(at, end)) == "async", text(word(skipSpaces(at + 5, end), end)) == "function" { return nil }
			items.append(Item(name: "default", kind: .function, range: place, children: function.body.map { statements($0, depth: depth + 1) } ?? []))
			return function.end
		default:
			return isTest && (Self.suites.contains(keyword) || Self.tests.contains(keyword)) ? test(keyword, place, end, depth: depth, &items) : nil
		}
	}

	/// Whether `export default` stands before a declaration that has no name.
	private func isDefault(_ place: Range<Int>) -> Bool {
		var words = code[max(0, place.lowerBound - 60)..<place.lowerBound].split(whereSeparator: \.isASCIISpace)
		if words.last.map({ $0.elementsEqual("async".utf8) }) == true { words.removeLast() }
		return words.last.map { $0.elementsEqual("default".utf8) } == true
	}

	/// All variables of `let a = 1, b, { c } = d`.
	private func variables(_ start: Int, _ end: Int, isConstant: Bool, depth: Int, _ items: inout [Item]) -> Int? {
		var at = start, last: Int?
		while let next = variable(at, end, isConstant: isConstant, depth: depth, &items) {
			last = next
			let comma = skipSpaces(next, end)
			guard byte(comma, end) == UInt8(ascii: ",") else { break }
			at = skipSpaces(comma + 1, end)
		}
		return last
	}

	/// One variable, returns the end of its value.
	private func variable(_ start: Int, _ end: Int, isConstant: Bool, depth: Int, _ items: inout [Item]) -> Int? {
		let name = word(start, end), kind: FileOutline.Kind = isConstant ? .constant : .property
		// Inside of a function only what has functions.
		let isListed = depth == 0
		guard !name.isEmpty else {
			guard isOpen(byte(start, end)) else { return nil }
			let close = skipGroup(start, end)
			if isListed { items += pattern((start + 1)..<max(start + 1, close - 1), kind) }
			return endOfVariable(close, end)
		}
		if text(name) == "enum" { return nil }
		var at = skipSpaces(name.upperBound, end)
		if byte(at, end) == UInt8(ascii: "!") { at = skipSpaces(at + 1, end) }
		if byte(at, end) == UInt8(ascii: ":") { at = min(skipType(at + 1, end), endOfValue(at + 1, end, isType: true)) }
		guard byte(at, end) == UInt8(ascii: "=") else {
			if isListed { add(Item(name: text(name), kind: kind, range: name), to: &items) }
			return max(at, name.upperBound)
		}
		if let function = functionValue(at + 1, end) {
			add(Item(name: text(name), kind: .function, range: name, children: function.body.map { statements($0, depth: depth + 1) } ?? []), to: &items)
			return function.end
		}
		let children = inside(value: at + 1, end, depth: depth + 1)
		if isListed || !children.isEmpty { add(Item(name: text(name), kind: kind, range: name, children: children), to: &items) }
		return endOfValue(at + 1, end)
	}

	/// The end of the value behind `{ a, b }`, which may have a type.
	private func endOfVariable(_ start: Int, _ end: Int) -> Int {
		var at = skipSpaces(start, end)
		if byte(at, end) == UInt8(ascii: ":") { at = min(skipType(at + 1, end), endOfValue(at + 1, end, isType: true)) }
		return byte(at, end) == UInt8(ascii: "=") ? endOfValue(at + 1, end) : at
	}

	/// The names made by `const { a, b: c, ...rest } = x`.
	private func pattern(_ range: Range<Int>, _ kind: FileOutline.Kind) -> [Item] {
		var items: [Item] = [], at = range.lowerBound
		while at < range.upperBound {
			let end = find(",", at, range.upperBound) ?? range.upperBound
			var start = skipSpaces(at, end)
			while byte(start, end) == UInt8(ascii: ".") { start += 1 }
			if let colon = find(":=", start, end), code[colon] == UInt8(ascii: ":") { start = skipSpaces(colon + 1, end) }
			if isOpen(byte(start, end)) {
				items += pattern((start + 1)..<max(start + 1, skipGroup(start, end) - 1), kind)
			} else {
				let name = word(start, end)
				if !name.isEmpty { items.append(Item(name: text(name), kind: kind, range: name)) }
			}
			at = end + 1
		}
		return items
	}

	private func cases(_ range: Range<Int>) -> [Item] {
		var items: [Item] = [], at = range.lowerBound
		while at < range.upperBound {
			if let name = memberName(skipSpaces(at, range.upperBound), range.upperBound) { items.append(Item(name: name.text, kind: .constant, range: name.range)) }
			at = (find(",", at, range.upperBound) ?? range.upperBound) + 1
		}
		return items
	}

	/// A plain, private or quoted name.
	private func memberName(_ at: Int, _ end: Int) -> (text: String, range: Range<Int>, end: Int)? {
		if byte(at, end) == JSTests.string {
			guard let title = JSTests.title(at: at, in: source) else { return nil }
			var close = at + 1
			while close < end, source[close] != source[at] { close += source[close] == UInt8(ascii: "\\") ? 2 : 1 }
			return (title.text, (at + 1)..<max(at + 1, min(close, end)), min(close + 1, end))
		}
		let name = word(at, end)
		return name.isEmpty ? nil : (text(name), name, name.upperBound)
	}

	/// Members of a class or type, or of an object, where only functions and what holds them are listed.
	private func members(_ range: Range<Int>, depth: Int, isObject: Bool = false) -> [Item] {
		guard depth < Self.maxDepth else { return [] }
		var items: [Item] = [], at = range.lowerBound
		let end = range.upperBound
		while at < end {
			at = skipSpaces(at, end)
			guard at < end else { break }
			if code[at] == UInt8(ascii: "@") {
				at = word(at + 1, end).upperBound
				while byte(at, end) == UInt8(ascii: ".") { at = word(at + 1, end).upperBound }
				if byte(at, end) == UInt8(ascii: "(") { at = skipGroup(at, end) }
				continue
			}
			guard let name = memberName(at, end) else {
				// `[key: string]: x`, `(): x`, `...other`, `static { }`
				if isOpen(code[at]) {
					at = skipGroup(at, end)
					if let function = function(at, end) { at = function.end } else if ":=".utf8.contains(byte(skipSpaces(at, end), end)) { at = endOfValue(at, end) }
				} else {
					at = code[at] == UInt8(ascii: ".") ? endOfValue(at, end) : at + 1
				}
				continue
			}
			var next = skipSpaces(name.end, end)
			if Self.modifiers.contains(name.text), next < end, !"(=:;?!<,}".utf8.contains(code[next]) {
				at = next
				continue
			}
			if "?!".utf8.contains(byte(next, end)) { next = skipSpaces(next + 1, end) }
			if let function = function(next, end) {
				add(Item(name: name.text, kind: .method, range: name.range, children: function.body.map { statements($0, depth: depth + 1) } ?? []), to: &items)
				at = function.end
				continue
			}
			var value = next
			if byte(next, end) == UInt8(ascii: ":") { value = isObject ? next : min(skipType(next + 1, end), endOfValue(next + 1, end, isType: true)) }
			if ":=".utf8.contains(byte(value, end)) {
				if let function = functionValue(value + 1, end) {
					add(Item(name: name.text, kind: .method, range: name.range, children: function.body.map { statements($0, depth: depth + 1) } ?? []), to: &items)
					at = function.end
					continue
				}
				let children = inside(value: value + 1, end, depth: depth + 1)
				if !isObject || !children.isEmpty { items.append(Item(name: name.text, kind: .property, range: name.range, children: children)) }
			} else if !isObject {
				items.append(Item(name: name.text, kind: .property, range: name.range))
			}
			// The type is passed over already.
			at = max(value > next && !":=".utf8.contains(byte(value, end)) ? value : endOfValue(value, end), name.end)
		}
		return items
	}

	/// `describe('name', () => { … })`, also with `.only` or `.each(…)`.
	private func test(_ keyword: String, _ place: Range<Int>, _ end: Int, depth: Int, _ items: inout [Item]) -> Int? {
		var at = place.upperBound
		while byte(at, end) == UInt8(ascii: ".") {
			at = word(at + 1, end).upperBound
			// The brackets of `.each([…])` come before those with the name.
			if byte(at, end) == UInt8(ascii: "("), let close = ends[at], byte(skipSpaces(close + 1, end), end) == UInt8(ascii: "(") { at = skipSpaces(close + 1, end) }
		}
		guard byte(at, end) == UInt8(ascii: "(") else { return nil }
		let close = max(at + 1, skipGroup(at, end) - 1)
		guard let name = memberName(skipSpaces(at + 1, close), close), byte(skipSpaces(at + 1, close), close) == JSTests.string else { return nil }
		items.append(Item(name: name.text, kind: Self.suites.contains(keyword) ? .type : .function, range: name.range,
		                  children: Self.suites.contains(keyword) ? functions(inCall: at, end, depth: depth) : []))
		return close + 1
	}

	/// The statements of the functions given to the call with this bracket.
	private func functions(inCall open: Int, _ end: Int, depth: Int) -> [Item] {
		let close = max(open + 1, skipGroup(open, end) - 1)
		var items: [Item] = [], argument = open + 1
		while argument < close {
			if let body = functionValue(argument, close)?.body { items += statements(body, depth: depth + 1) }
			argument = (find(",", argument, close) ?? close) + 1
		}
		return items
	}
}
