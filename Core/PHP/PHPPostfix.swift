import Foundation

/// `$items.foreach` in PHP: the expression before a dot becomes a statement around it, offered by
/// the completion with the names after the dot. gopls has the same for Go.
nonisolated public enum PHPPostfix {
	private struct Template {
		let name: String
		/// `%` is the expression.
		let text: String
		/// Only for an expression that starts its line.
		var isStatement = true
	}

	private static let templates = [
		Template(name: "if", text: "if (%) {\n\t$0\n}"),
		Template(name: "else", text: "if (!%) {\n\t$0\n}"),
		Template(name: "null", text: "if (% === null) {\n\t$0\n}"),
		Template(name: "notnull", text: "if (% !== null) {\n\t$0\n}"),
		Template(name: "foreach", text: "foreach (% as ${1:\\$item}) {\n\t$0\n}"),
		Template(name: "return", text: "return %;"),
		Template(name: "echo", text: "echo %;"),
		Template(name: "var", text: "\\$${1:value} = %;"),
		Template(name: "throw", text: "throw %;"),
		Template(name: "isset", text: "isset(%)", isStatement: false),
		Template(name: "count", text: "count(%)", isStatement: false),
		Template(name: "not", text: "!%", isStatement: false),
	]

	/// The proposals for the word that starts at `anchor`, right after the dot. `caret` ends the word.
	public static func items(at anchor: Int, caret: Int, in rope: Rope, indent: String) -> [CompletionItem] {
		guard anchor > 1, rope.byte(at: anchor - 1) == UInt8(ascii: "."), let start = expressionStart(before: anchor - 1, in: rope) else { return [] }
		let line = rope.line(containing: anchor), lineStart = rope.offset(ofLine: line)
		let isStatement = start >= lineStart && rope.bytes(in: lineStart..<start).allSatisfy { $0 == 0x20 || $0 == 0x09 }
		let expression = rope.string(in: start..<anchor - 1)
		return templates.filter { isStatement || !$0.isStatement }.compactMap { template in
			let source = template.text.replacing("\t", with: indent).replacing("%", with: Surround.escaped(expression))
			var item = CompletionItem(["label": .string(template.name), "kind": 15, "insertText": .string(source), "insertTextFormat": 2, "sortText": ""])
			item?.range = LSPRange(start: rope.position(ofByte: start, encoding: .utf16), end: rope.position(ofByte: caret, encoding: .utf16))
			item?.documentation = Snippet(parsing: source).text
			item?.resolved = true
			item?.isTemplate = true
			return item
		}
	}

	/// Where the variable, call or chain that ends at `end` begins. Nil when there is none, as after a number.
	static func expressionStart(before end: Int, in rope: Rope) -> Int? {
		let floor = max(0, end - 2000)
		let bytes = rope.bytes(in: floor..<end)
		var at = bytes.count
		func isWord(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) || byte == 0x5F || byte >= 0x80 || byte == 0x5C }
		func ends(with text: String) -> Bool { at >= text.utf8.count && bytes[(at - text.utf8.count)..<at].elementsEqual(text.utf8) }
		while true {
			var found = false
			// `(…)` and `[…]`, strings in them are skipped over.
			while at > 0, bytes[at - 1] == UInt8(ascii: ")") || bytes[at - 1] == UInt8(ascii: "]") {
				var depth = 0, quote: UInt8?
				repeat {
					at -= 1
					let byte = bytes[at]
					if let open = quote {
						if byte == open, at == 0 || bytes[at - 1] != 0x5C { quote = nil }
					} else if byte == 0x22 || byte == 0x27 {
						quote = byte
					} else if byte == UInt8(ascii: ")") || byte == UInt8(ascii: "]") {
						depth += 1
					} else if byte == UInt8(ascii: "(") || byte == UInt8(ascii: "[") {
						depth -= 1
					}
				} while at > 0 && depth > 0
				guard depth == 0 else { return nil }
				found = true
			}
			let word = at
			while at > 0, isWord(bytes[at - 1]) { at -= 1 }
			if at < word {
				if (0x30...0x39).contains(bytes[at]) { return nil }
				found = true
			}
			if at > 0, bytes[at - 1] == UInt8(ascii: "$") { at -= 1 }
			guard found else { return nil }
			if ends(with: "?->") { at -= 3 } else if ends(with: "->") || ends(with: "::") { at -= 2 } else { break }
		}
		if ends(with: "new "), at == 4 || !isWord(bytes[at - 5]) { at -= 4 }
		return floor + at
	}
}
