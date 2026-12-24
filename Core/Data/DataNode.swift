/// A value of a YAML or JSON file with its place, for the checks. Offsets are bytes.
nonisolated struct DataNode: Sendable {
	struct Entry: Sendable {
		let key: String
		let keyRange: Range<Int>
		let value: DataNode
	}

	enum Value: Sendable {
		case null, bool(Bool), number(Double), string(String), list([DataNode]), map([Entry])
		/// Stands for something this reader does not follow, as an alias or a value with a tag.
		case unknown
	}

	var range: Range<Int>
	var value: Value
}

nonisolated struct DataProblem: Equatable, Sendable {
	enum Kind: Equatable, Sendable {
		case unexpected(String), unexpectedEnd, unterminatedString, tab, indentation, tooDeep
		case duplicateKey(String)
		/// Of a schema: `known` is a similar key that exists.
		case unknownKey(String, known: String?), missingKey(String), wrongType(expected: [String]), notOneOf([String])
	}

	let kind: Kind
	let range: Range<Int>
}

/// Reads JSON (with comments) and the YAML of configuration files. A mistake ends the reading, what is
/// only unusual becomes `.unknown`, so that no correct file is called wrong.
nonisolated struct DataParser {
	private struct Stop: Error { let problem: DataProblem }
	private static let maxDepth = 100

	private let bytes: [UInt8]
	private let isYAML: Bool
	private var at = 0
	private var duplicates: [DataProblem] = []

	/// The documents of the file (one in JSON), nil for each part that was not read to its end.
	static func parse(_ source: [UInt8], yaml: Bool) -> (documents: [DataNode], problems: [DataProblem]) {
		var parser = DataParser(bytes: source, isYAML: yaml)
		var documents: [DataNode] = []
		do {
			if yaml { try parser.stream(&documents) } else {
				try parser.skipFlowSpace()
				if parser.at < source.count {
					documents.append(try parser.flow(0))
					try parser.skipFlowSpace()
					if parser.at < source.count { throw parser.unexpected() }
				}
			}
			return (documents, parser.duplicates)
		} catch let stop as Stop {
			return ([], parser.duplicates + [stop.problem])
		} catch { return ([], []) }
	}

	private init(bytes: [UInt8], isYAML: Bool) { (self.bytes, self.isYAML) = (bytes, isYAML) }

	// MARK: Characters

	private func byte(_ offset: Int) -> UInt8 { offset >= 0 && offset < bytes.count ? bytes[offset] : 0x0A }
	private var now: UInt8 { byte(at) }
	private static func isBlank(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 }
	private static func ends(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D }
	private func text(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }
	private func column(_ offset: Int) -> Int {
		var start = offset
		while start > 0, bytes[start - 1] != 0x0A { start -= 1 }
		return offset - start
	}
	private func lineEnd(_ offset: Int) -> Int {
		var end = offset
		while end < bytes.count, bytes[end] != 0x0A { end += 1 }
		return end
	}

	private func unexpected() -> Stop {
		guard at < bytes.count else { return Stop(problem: .init(kind: .unexpectedEnd, range: max(0, bytes.count - 1)..<bytes.count)) }
		var end = at + 1
		while end < bytes.count, end - at < 30, !Self.ends(bytes[end]), !",:{}[]\"".utf8.contains(bytes[end]) { end += 1 }
		while end < bytes.count, bytes[end] & 0xC0 == 0x80 { end += 1 }
		return Stop(problem: .init(kind: .unexpected(text(at..<end)), range: at..<end))
	}

	private mutating func note(_ entry: DataNode.Entry, _ known: inout Set<String>) {
		// `<<` may be there several times.
		if !known.insert(entry.key).inserted, entry.key != "<<" { duplicates.append(.init(kind: .duplicateKey(entry.key), range: entry.keyRange)) }
	}

	// MARK: JSON and the flow style of YAML

	private mutating func skipFlowSpace() throws {
		while at < bytes.count {
			if Self.ends(now) { at += 1 } else if isYAML, now == 0x23, at == 0 || Self.ends(byte(at - 1)) { at = lineEnd(at) } else if !isYAML, now == 0x2F, byte(at + 1) == 0x2F {
				at = lineEnd(at)
			} else if !isYAML, now == 0x2F, byte(at + 1) == 0x2A {
				at += 2
				while at < bytes.count, !(now == 0x2A && byte(at + 1) == 0x2F) { at += 1 }
				at = min(at + 2, bytes.count)
			} else { return }
		}
	}

	private mutating func flow(_ depth: Int) throws -> DataNode {
		guard depth < Self.maxDepth else { throw Stop(problem: .init(kind: .tooDeep, range: at..<at + 1)) }
		let start = at
		let isMap = now == 0x7B, close: UInt8 = isMap ? 0x7D : 0x5D
		guard isMap || now == 0x5B else { return try flowScalar(isKey: false) }
		at += 1
		var entries: [DataNode.Entry] = [], items: [DataNode] = [], known: Set<String> = []
		while true {
			try skipFlowSpace()
			guard at < bytes.count else { throw unexpected() }
			if now == close { break }
			let first = at
			if isMap {
				if isYAML, now == 0x3F, Self.ends(byte(at + 1)) { at += 1; try skipFlowSpace() }
				let key = try flowKey()
				try skipFlowSpace()
				var value = DataNode(range: key.range, value: .null)
				if now == 0x3A {
					at += 1
					try skipFlowSpace()
					if now != 0x2C && now != close { value = try flow(depth + 1) }
				} else if !isYAML { throw unexpected() }
				let entry = DataNode.Entry(key: key.text, keyRange: key.range, value: value)
				note(entry, &known)
				entries.append(entry)
			} else {
				var item = try flow(depth + 1)
				try skipFlowSpace()
				// `[a: b]` is a list with a map.
				if isYAML, now == 0x3A {
					at += 1
					try skipFlowSpace()
					_ = now == 0x2C || now == close ? nil : try flow(depth + 1)
					item = DataNode(range: first..<at, value: .unknown)
				}
				items.append(item)
			}
			try skipFlowSpace()
			guard at < bytes.count else { throw unexpected() }
			if now == close { break }
			guard now == 0x2C else { throw unexpected() }
			let comma = at
			at += 1
			try skipFlowSpace()
			// A comma at the end is a mistake in JSON only.
			if !isYAML, now == close { throw Stop(problem: .init(kind: .unexpected(","), range: comma..<comma + 1)) }
		}
		at += 1
		return DataNode(range: start..<at, value: isMap ? .map(entries) : .list(items))
	}

	private mutating func flowKey() throws -> (text: String, range: Range<Int>) {
		let start = at
		if !isYAML, now != 0x22 { throw unexpected() }
		let node = try flowScalar(isKey: true)
		return (scalarText(node), start..<node.range.upperBound)
	}

	private func scalarText(_ node: DataNode) -> String {
		if case .string(let text) = node.value { return text }
		return text(node.range)
	}

	private mutating func flowScalar(isKey: Bool) throws -> DataNode {
		let start = at
		if now == 0x22 || isYAML && now == 0x27 { return try quoted() }
		if isYAML, let found = try property() { return found }
		var end = at
		while at < bytes.count, !",[]{}\n".utf8.contains(now), !(now == 0x3A && (Self.ends(byte(at + 1)) || ",[]{}".utf8.contains(byte(at + 1)))),
		      !(now == 0x23 && Self.ends(byte(at - 1))), isYAML || !":\"/".utf8.contains(now) {
			at += 1
			if !Self.ends(byte(at - 1)) { end = at }
		}
		guard end > start else { throw unexpected() }
		// Plain text may go on in the next line.
		if isYAML, now == 0x0A, !isKey {
			let save = at
			try skipFlowSpace()
			if at < bytes.count, !",]}:[{\"'".utf8.contains(now) {
				_ = try flowScalar(isKey: false)
				return DataNode(range: start..<at, value: .string(text(start..<at)))
			}
			at = save
		}
		let value = plain(start..<end)
		if !isYAML, case .string = value {
			at = start
			throw unexpected()
		}
		return DataNode(range: start..<end, value: isKey && isYAML ? .string(text(start..<end)) : value)
	}

	private func plain(_ range: Range<Int>) -> DataNode.Value {
		let text = text(range)
		switch text {
		case "null": return .null
		case "true": return .bool(true)
		case "false": return .bool(false)
		case "~", "Null", "NULL": if isYAML { return .null }
		case "True", "TRUE": if isYAML { return .bool(true) }
		case "False", "FALSE": if isYAML { return .bool(false) }
		default: break
		}
		// Most values are no numbers, and patterns are slow for a file full of them.
		guard let first = text.utf8.first, (0x30...0x39).contains(first) || "+-.".utf8.contains(first) else { return .string(text) }
		if isNumber(range), let number = Double(text) { return .number(number) }
		if isYAML, text.wholeMatch(of: #/[-+]?(\d[\d_]*|0x[\da-fA-F]+|0o?[0-7]+|\d*\.\d+)/#) != nil { return .number(Double(text) ?? 0) }
		return .string(text)
	}

	/// A number as JSON writes it.
	private func isNumber(_ range: Range<Int>) -> Bool {
		var i = range.lowerBound
		func digits() -> Int {
			let start = i
			while i < range.upperBound, (0x30...0x39).contains(bytes[i]) { i += 1 }
			return i - start
		}
		if bytes[i] == 0x2D { i += 1 }
		let whole = i, count = digits()
		guard count == 1 || count > 1 && bytes[whole] != 0x30 else { return false }
		if i < range.upperBound, bytes[i] == 0x2E {
			i += 1
			guard digits() > 0 else { return false }
		}
		if i < range.upperBound, bytes[i] | 0x20 == 0x65 {
			i += 1
			if i < range.upperBound, bytes[i] == 0x2B || bytes[i] == 0x2D { i += 1 }
			guard digits() > 0 else { return false }
		}
		return i == range.upperBound
	}

	/// A quoted text. Its value keeps the common escapes only, which is enough for keys and choices.
	private mutating func quoted() throws -> DataNode {
		let start = at, quote = now
		var out: [UInt8] = []
		at += 1
		while true {
			guard at < bytes.count, isYAML || now != 0x0A else {
				throw Stop(problem: .init(kind: .unterminatedString, range: start..<min(lineEnd(start), bytes.count)))
			}
			if now == quote {
				if quote == 0x27, byte(at + 1) == 0x27 { out.append(0x27); at += 2; continue }
				at += 1
				return DataNode(range: start..<at, value: .string(String(decoding: out, as: UTF8.self)))
			}
			if quote == 0x22, now == 0x5C {
				let next = byte(at + 1)
				out.append(next == 0x6E ? 0x0A : next == 0x74 ? 0x09 : next)
				at += 2
			} else {
				out.append(now)
				at += 1
			}
		}
	}

	/// An anchor, alias or tag. An alias is a value of its own, a tag hides what follows, an anchor says nothing.
	private mutating func property() throws -> DataNode? {
		let start = at
		func word() -> Int {
			var end = at
			while end < bytes.count, !Self.ends(bytes[end]), !",[]{}".utf8.contains(bytes[end]) { end += 1 }
			return end
		}
		if now == 0x2A { // *
			at = word()
			return DataNode(range: start..<at, value: .unknown)
		}
		return nil
	}

	// MARK: Blocks of YAML

	/// Moves to the next line with something in it. False at the end of the document.
	private mutating func skipLines() throws -> Bool {
		while at < bytes.count {
			let lineStart = at - column(at)
			var i = at
			while i < bytes.count, bytes[i] == 0x20 { i += 1 }
			if byte(i) == 0x09 {
				let firstTab = i
				while i < bytes.count, Self.isBlank(bytes[i]) { i += 1 }
				// A tab before nothing or before brackets is harmless.
				if !Self.ends(byte(i)), byte(i) != 0x23, !"{}[]".utf8.contains(byte(i)), at == lineStart {
					throw Stop(problem: .init(kind: .tab, range: firstTab..<i))
				}
			}
			if i >= bytes.count { at = i; return false }
			if bytes[i] == 0x0A || bytes[i] == 0x0D { at = i + 1; continue }
			if bytes[i] == 0x23 { at = min(lineEnd(i) + 1, bytes.count); continue }
			if i == lineStart, isMarker(i) { at = i; return false }
			at = i
			return true
		}
		return false
	}

	/// `---` or `...` at the start of a line.
	private func isMarker(_ offset: Int) -> Bool {
		let mark = bytes[offset..<min(offset + 3, bytes.count)]
		return (mark.elementsEqual("---".utf8) || mark.elementsEqual("...".utf8)) && Self.ends(byte(offset + 3))
	}

	private mutating func stream(_ documents: inout [DataNode]) throws {
		if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { at = 3 }
		while at < bytes.count {
			// Directives stand before the first `---`.
			while now == 0x25 { at = min(lineEnd(at) + 1, bytes.count) }
			if try skipLines() {
				documents.append(try block(parent: -1, depth: 0))
				if try skipLines() { throw Stop(problem: .init(kind: .indentation, range: at..<lineEnd(at))) }
			}
			guard at < bytes.count else { return }
			at += 3
			// `--- text` starts a document on the same line.
			while Self.isBlank(now) { at += 1 }
			if now == 0x23 { at = lineEnd(at) }
		}
	}

	/// The value whose first character is at `at`, indented more than `parent`.
	private mutating func block(parent: Int, depth: Int, inSequence: Bool = false) throws -> DataNode {
		guard depth < Self.maxDepth else { throw Stop(problem: .init(kind: .tooDeep, range: at..<at + 1)) }
		let start = at
		var isTagged = false
		while now == 0x26 || now == 0x21 { // & !
			if now == 0x21 { isTagged = true }
			while !Self.ends(now) { at += 1 }
			while Self.isBlank(now) { at += 1 }
			if now == 0x23 || now == 0x0A || now == 0x0D {
				at = lineEnd(at)
				guard try skipLines(), column(at) > parent || now == 0x2D && column(at) == parent else { return DataNode(range: start..<min(start + 1, bytes.count), value: .unknown) }
			}
		}
		var node: DataNode
		let indent = column(at)
		if now == 0x2D, Self.ends(byte(at + 1)) {
			node = try sequence(indent, depth)
		} else if now == 0x3F, Self.ends(byte(at + 1)) {
			// A complex key: nothing of what is below is read.
			at = lineEnd(at)
			while try skipLines(), column(at) >= indent { at = lineEnd(at) }
			node = DataNode(range: start..<at, value: .unknown)
		} else if keyEnd(at) != nil {
			node = try mapping(indent, depth)
		} else {
			node = try scalar(parent: parent)
		}
		if isTagged { node.value = .unknown }
		return node
	}

	private mutating func sequence(_ indent: Int, _ depth: Int) throws -> DataNode {
		let start = at
		var items: [DataNode] = [], end = at
		while now == 0x2D, Self.ends(byte(at + 1)) {
			let dash = at
			at += 1
			while Self.isBlank(now) { at += 1 }
			if now == 0x23 { at = lineEnd(at) }
			if now == 0x0A || now == 0x0D || at >= bytes.count {
				if try skipLines(), column(at) > indent { items.append(try block(parent: indent, depth: depth + 1)) } else { items.append(DataNode(range: dash..<dash + 1, value: .null)) }
			} else {
				items.append(try block(parent: indent, depth: depth + 1, inSequence: true))
			}
			end = items.last?.range.upperBound ?? end
			guard try skipLines(), column(at) == indent else { break }
		}
		if at < bytes.count, !isMarker(at) || column(at) > 0, column(at) > indent, now != 0x0A { throw Stop(problem: .init(kind: .indentation, range: at..<lineEnd(at))) }
		return DataNode(range: start..<max(end, start + 1), value: .list(items))
	}

	/// Where the `:` after a key on this line is, nil when the line does not start with one.
	private func keyEnd(_ offset: Int) -> Int? {
		var i = offset
		let first = byte(i)
		if first == 0x22 || first == 0x27 {
			i += 1
			while i < bytes.count, bytes[i] != first, bytes[i] != 0x0A { i += first == 0x22 && bytes[i] == 0x5C ? 2 : 1 }
			guard byte(i) == first else { return nil }
			i += 1
			while Self.isBlank(byte(i)) { i += 1 }
			return byte(i) == 0x3A && Self.ends(byte(i + 1)) ? i : nil
		}
		if first == 0x7B || first == 0x5B || first == 0x7C || first == 0x3E || first == 0x23 { return nil }
		while i < bytes.count, bytes[i] != 0x0A {
			if bytes[i] == 0x3A, Self.ends(byte(i + 1)) { return i }
			if bytes[i] == 0x23, Self.isBlank(byte(i - 1)) { return nil }
			i += 1
		}
		return nil
	}

	private mutating func mapping(_ indent: Int, _ depth: Int) throws -> DataNode {
		let start = at
		var entries: [DataNode.Entry] = [], known: Set<String> = [], end = at
		while true {
			guard let colon = keyEnd(at) else {
				if now == 0x3F, Self.ends(byte(at + 1)) {
					while try skipLines(), column(at) >= indent { at = lineEnd(at) }
					return DataNode(range: start..<max(end, start + 1), value: .unknown)
				}
				throw unexpected()
			}
			let keyStart = at
			var key: String, keyRange: Range<Int>
			if now == 0x22 || now == 0x27 {
				let node = try quoted()
				(key, keyRange) = (scalarText(node), node.range)
			} else {
				var last = colon
				while last > keyStart, Self.isBlank(bytes[last - 1]) { last -= 1 }
				// `&anchor key`
				var first = keyStart
				if byte(first) == 0x26 { while !Self.ends(byte(first)) { first += 1 }; while first < last, Self.isBlank(byte(first)) { first += 1 } }
				(key, keyRange) = (text(first..<last), first..<last)
			}
			at = colon + 1
			while Self.isBlank(now) { at += 1 }
			if now == 0x23 { at = lineEnd(at) }
			var value = DataNode(range: keyRange, value: .null)
			if at >= bytes.count || now == 0x0A || now == 0x0D {
				at = lineEnd(at)
				if try skipLines(), column(at) > indent || column(at) == indent && now == 0x2D && Self.ends(byte(at + 1)) { value = try block(parent: indent, depth: depth + 1) }
			} else {
				value = try inlineValue(parent: indent, depth: depth + 1)
			}
			let entry = DataNode.Entry(key: key, keyRange: keyRange, value: value)
			note(entry, &known)
			entries.append(entry)
			end = max(keyRange.upperBound, value.range.upperBound)
			guard try skipLines() else { break }
			let next = column(at)
			if next == indent { continue }
			if next > indent { throw Stop(problem: .init(kind: .indentation, range: at..<lineEnd(at))) }
			break
		}
		return DataNode(range: start..<end, value: .map(entries))
	}

	/// What stands after `key:` on its line.
	private mutating func inlineValue(parent: Int, depth: Int) throws -> DataNode {
		let start = at
		if now == 0x26 || now == 0x21 {
			let isTag = now == 0x21
			while !Self.ends(now) { at += 1 }
			while Self.isBlank(now) { at += 1 }
			if now == 0x23 { at = lineEnd(at) }
			var value = DataNode(range: start..<at, value: .unknown)
			if at >= bytes.count || now == 0x0A || now == 0x0D {
				at = lineEnd(at)
				if try skipLines(), column(at) > parent || column(at) == parent && now == 0x2D && Self.ends(byte(at + 1)) { value = try block(parent: parent, depth: depth) }
			} else {
				value = try inlineValue(parent: parent, depth: depth)
			}
			if isTag { value.value = .unknown }
			return value
		}
		// `a: b: c`
		if now != 0x22, now != 0x27, let colon = keyEnd(at) { throw Stop(problem: .init(kind: .unexpected(":"), range: colon..<colon + 1)) }
		return try scalar(parent: parent)
	}

	private mutating func scalar(parent: Int) throws -> DataNode {
		let start = at
		func closed(_ node: DataNode) throws -> DataNode {
			while Self.isBlank(now) { at += 1 }
			if now == 0x23, Self.isBlank(byte(at - 1)) { at = lineEnd(at) }
			guard at >= bytes.count || now == 0x0A || now == 0x0D else { throw unexpected() }
			return node
		}
		if now == 0x7C || now == 0x3E { // | >
			at = lineEnd(at)
			var end = at
			// Everything indented more belongs to the text, comments and tabs too.
			while at < bytes.count {
				let line = at + 1
				var i = line
				while byte(i) == 0x20 { i += 1 }
				guard line < bytes.count else { at = bytes.count; break }
				if byte(i) == 0x0A || byte(i) == 0x0D || i >= bytes.count { at = lineEnd(i); continue }
				guard i - line > parent else { break }
				at = lineEnd(i)
				end = at
			}
			at = min(at, bytes.count)
			return DataNode(range: start..<max(end, start + 1), value: .string(text(start..<max(end, start + 1))))
		}
		if now == 0x22 || now == 0x27 { return try closed(quoted()) }
		if now == 0x7B || now == 0x5B { return try closed(flow(0)) }
		if let found = try property() { return try closed(found) }
		if now == 0x40 || now == 0x60 || now == 0x25 { throw unexpected() } // @ ` %
		func lineContent() -> Int {
			var i = at, end = at
			while i < bytes.count, bytes[i] != 0x0A, !(bytes[i] == 0x23 && i > at && Self.isBlank(bytes[i - 1])) {
				if !Self.ends(bytes[i]) { end = i + 1 }
				i += 1
			}
			return end
		}
		var end = lineContent()
		at = lineEnd(at)
		var isLong = false
		// Text goes on while the lines are indented more.
		while true {
			let save = at
			guard try skipLines(), column(at) > parent else { at = save; break }
			if keyEnd(at) != nil { throw Stop(problem: .init(kind: .indentation, range: at..<lineEnd(at))) }
			isLong = true
			end = lineContent()
			at = lineEnd(at)
		}
		return DataNode(range: start..<end, value: isLong ? .string(text(start..<end)) : plain(start..<end))
	}
}
