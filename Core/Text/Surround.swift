import Foundation

/// Code › Surround With…: a statement put around the selected lines.
nonisolated public struct Surround: Sendable, Equatable {
	/// As shown in the menu, the statement as it is written.
	public let title: String
	/// Lines before and after, with the places to fill in as `$1` and `${1:text}`.
	let head: String, tail: String

	private init(_ title: String, _ head: String, _ tail: String) { (self.title, self.head, self.tail) = (title, head, tail) }

	/// The statements of a language. Empty for one without any.
	public static func choices(for language: SyntaxLanguage?) -> [Surround] {
		switch language?.name {
		case SyntaxLanguage.php.name:
			[Surround("if", "if (${1:true}) {", "}"), Surround("if / else", "if (${1:true}) {", "} else {\n\t$2\n}"),
			 Surround("foreach", "foreach (${1:\\$items} as ${2:\\$item}) {", "}"), Surround("for", "for (${1:\\$i = 0; \\$i < \\$count; \\$i++}) {", "}"),
			 Surround("while", "while (${1:true}) {", "}"), Surround("try / catch", "try {", "} catch (${1:\\\\Throwable} \\$e) {\n\t${2:throw \\$e;}\n}"),
			 Surround("try / finally", "try {", "} finally {\n\t$1\n}"), Surround("function", "\\$${1:callback} = function ($2) {", "};")]
		case SyntaxLanguage.go.name:
			[Surround("if", "if ${1:true} {", "}"), Surround("if / else", "if ${1:true} {", "} else {\n\t$2\n}"),
			 Surround("for", "for ${1:i := 0; i < n; i++} {", "}"), Surround("for range", "for ${1:_, value} := range ${2:values} {", "}"),
			 Surround("func", "func() {", "}()"), Surround("go func", "go func() {", "}()"), Surround("defer func", "defer func() {", "}()")]
		case SyntaxLanguage.javascript.name:
			[Surround("if", "if (${1:true}) {", "}"), Surround("if / else", "if (${1:true}) {", "} else {\n\t$2\n}"),
			 Surround("for", "for (const ${1:item} of ${2:items}) {", "}"), Surround("while", "while (${1:true}) {", "}"),
			 Surround("try / catch", "try {", "} catch (${1:error}) {\n\t$2\n}")]
		case SyntaxLanguage.latte.name:
			[Surround("{if}", "{if ${1:true\\}}", "{/if}"), Surround("{foreach}", "{foreach ${1:\\$items} as ${2:\\$item\\}}", "{/foreach}"),
			 Surround("{block}", "{block ${1:name\\}}", "{/block}"), Surround("<div>", "<${1:div}>", "</${1:div}>")]
		case SyntaxLanguage.html.name, SyntaxLanguage.vue.name: [Surround("<div>", "<${1:div}>", "</${1:div}>")]
		default: []
		}
	}

	/// The lines of `selection` and the snippet that takes their place.
	public func snippet(for selection: Range<Int>, in rope: Rope, indent: String) -> (range: Range<Int>, snippet: Snippet) {
		let first = rope.line(containing: selection.lowerBound)
		let atStart = !selection.isEmpty && selection.upperBound == rope.offset(ofLine: rope.line(containing: selection.upperBound))
		let last = max(first, rope.line(containing: selection.upperBound) - (atStart ? 1 : 0))
		let lines = (first...last).map { rope.string(in: rope.lineRange($0)) }
		func leading(_ line: String) -> Int { line.utf8.prefix { $0 == 0x20 || $0 == 0x09 }.count }
		let filled = lines.filter { !$0.allSatisfy(\.isWhitespace) }
		// The first line decides where the statement stands, what lies further left stays readable.
		let common = min(filled.map(leading).min() ?? 0, leading(lines[0]))
		let body = lines.map { line in
			let rest = String(decoding: line.utf8.dropFirst(min(common, leading(line))), as: UTF8.self)
			return rest.isEmpty ? "" : indent + Self.escaped(rest)
		}
		func indented(_ text: String) -> String { text.replacingOccurrences(of: "\t", with: indent) }
		let source = indented(head) + "\n" + body.joined(separator: "\n") + "\n" + indented(tail)
		let start = rope.offset(ofLine: first) + common
		return (start..<max(start, rope.lineRange(last).upperBound), Snippet(parsing: source))
	}

	/// Code as a snippet writes it.
	static func escaped(_ code: String) -> String {
		code.replacing(#/[\\$}]/#) { "\\" + $0.output }
	}
}
