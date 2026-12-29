import AppKit

/// Commands that need the language: comments, closing brackets, smart indentation.
/// They look at the lexer's tokens, so nothing indents inside strings and comments.
extension EditorView {
	/// Kind of the token around `offset` (strictly inside it), nil in plain code.
	func tokenKind(around offset: Int) -> TokenKind? {
		guard let highlighter else { return nil }
		let line = rope.line(containing: offset)
		let column = offset - rope.offset(ofLine: line)
		return highlighter.tokens(line: line, in: rope).first { $0.start < column && column < $0.end }?.kind
	}

	/// Whether the character just before `offset` belongs to a string or comment (also at its end,
	/// like a line comment the caret ends).
	public func typedInStringOrComment(_ offset: Int) -> Bool {
		guard offset > 0, let highlighter else { return false }
		let line = rope.line(containing: offset - 1)
		let column = offset - 1 - rope.offset(ofLine: line)
		let kind = highlighter.tokens(line: line, in: rope).first { $0.start <= column && column < $0.end }?.kind
		return kind == .string || kind == .comment || kind == .escape
	}

	/// Whether names of a database, keys of an array or templates may go to the string at the place.
	func isInNamedString(_ offset: Int) -> Bool {
		if isInClassName(offset) || isInWebName(offset) { return true }
		guard let highlighter, let name = language?.name, [SyntaxLanguage.php.name, SyntaxLanguage.go.name, SyntaxLanguage.latte.name].contains(name) else { return false }
		let line = rope.line(containing: offset), start = rope.offset(ofLine: line)
		let before = rope.bytes(in: start..<offset)
		if name == SyntaxLanguage.latte.name { return LatteBlocks.isInFileName(before) }
		if name == SyntaxLanguage.go.name { return GoLexer.isInSQL(before[...], from: highlighter.state(atLine: line, in: rope)) }
		return PHPLexer.isInSQL(before[...], from: highlighter.state(atLine: line, in: rope)) || PHPStringContext.isPossible(at: offset, before: before[...])
	}

	/// Whether a value of an HTML attribute or a variable of CSS is written before the offset.
	private func isInWebName(_ offset: Int) -> Bool {
		guard let name = language?.name, [SyntaxLanguage.html.name, SyntaxLanguage.latte.name, SyntaxLanguage.vue.name, SyntaxLanguage.css.name].contains(name) else { return false }
		let before = rope.bytes(in: max(0, offset - 4096)..<offset)
		if WebPlace.isInVariable(before) { return true }
		return name != SyntaxLanguage.vue.name && name != SyntaxLanguage.css.name && WebPlace.isInKnownValue(before, isLatte: name == SyntaxLanguage.latte.name)
	}

	/// Whether the name of a CSS class is written before the offset.
	func isInClassName(_ offset: Int) -> Bool {
		guard let kind = language.flatMap(ClassNames.Kind.init(language:)) else { return false }
		let before = rope.bytes(in: max(0, offset - 4096)..<offset)
		return ClassNames.written(at: before.count, in: before, kind: kind) != nil
	}

	/// Kind of the token holding the byte before `offset`.
	private func tokenKind(endingAt offset: Int) -> TokenKind? {
		guard offset > 0, let highlighter else { return nil }
		let line = rope.line(containing: offset - 1)
		let column = offset - 1 - rope.offset(ofLine: line)
		return highlighter.tokens(line: line, in: rope).first { $0.start <= column && column < $0.end }?.kind
	}

	private func inStringOrComment(_ offset: Int) -> Bool {
		guard let kind = tokenKind(around: offset) else { return false }
		return kind == .string || kind == .comment || kind == .escape
	}

	private func byte(before offset: Int) -> UInt8 { offset > 0 ? rope.byte(at: offset - 1) : 0 }
	private func byte(at offset: Int) -> UInt8 { offset < rope.byteCount ? rope.byte(at: offset) : 0 }

	/// One indentation unit of the document.
	var indentUnit: String {
		format.indentStyle == .tab ? "\t" : String(repeating: " ", count: max(1, format.indentSize))
	}

	// MARK: Comments

	/// ⌘/: comments the selected lines out, or back in when all of them are comments.
	@objc public func toggleComment(_ sender: Any?) {
		guard let language else { return NSSound.beep() }
		var edits: [(Range<Int>, String)] = []
		for block in selectedLineBlocks() {
			let state = highlighter?.state(atLine: block.lowerBound, in: rope) ?? .start
			switch language.comment(at: state) {
			case .line(let prefix):
				edits += lineCommentEdits(block, prefix: Array(prefix.utf8))
			case .block(let open, let close):
				edits += blockCommentEdits(block, open: Array(open.utf8), close: Array(close.utf8))
			}
		}
		guard !edits.isEmpty else { return }
		apply(ChangeSet(edits), kind: .other) { selections.mapped(through: $0) }
	}

	/// Leading whitespace length and the line bytes, nil for a blank line.
	private func content(of line: Int) -> (indent: Int, bytes: [UInt8])? {
		let bytes = rope.bytes(in: rope.lineRange(line))
		guard let first = bytes.firstIndex(where: { !EditorBytes.isWhitespace($0) }) else { return nil }
		return (first, bytes)
	}

	private func lineCommentEdits(_ block: ClosedRange<Int>, prefix: [UInt8]) -> [(Range<Int>, String)] {
		let lines = block.compactMap { line in content(of: line).map { (line, $0.indent, $0.bytes) } }
		guard !lines.isEmpty else { return [] }
		let commented = lines.allSatisfy { _, indent, bytes in bytes[indent...].starts(with: prefix) }
		if commented {
			return lines.map { line, indent, bytes in
				let start = rope.offset(ofLine: line) + indent
				let space = bytes.count > indent + prefix.count && bytes[indent + prefix.count] == 0x20 ? 1 : 0
				return (start..<(start + prefix.count + space), "")
			}
		}
		// Insert at the smallest indentation, so the comment markers line up.
		guard let column = lines.map(\.1).min() else { return [] }
		let text = String(decoding: prefix, as: UTF8.self) + " "
		return lines.map { line, _, _ in
			let at = rope.offset(ofLine: line) + column
			return (at..<at, text)
		}
	}

	private func blockCommentEdits(_ block: ClosedRange<Int>, open: [UInt8], close: [UInt8]) -> [(Range<Int>, String)] {
		guard let first = (block.lowerBound...block.upperBound).first(where: { content(of: $0) != nil }),
		      let last = (block.lowerBound...block.upperBound).reversed().first(where: { content(of: $0) != nil }),
		      let head = content(of: first), let tail = content(of: last) else { return [] }
		let start = rope.offset(ofLine: first) + head.indent
		var endIndex = tail.bytes.count
		while endIndex > 0 && EditorBytes.isWhitespace(tail.bytes[endIndex - 1]) { endIndex -= 1 }
		let end = rope.offset(ofLine: last) + endIndex
		let text = rope.bytes(in: start..<end)
		if text.starts(with: open) && text.count >= open.count + close.count && Array(text.suffix(close.count)) == close {
			let openSpace = text.count > open.count && text[open.count] == 0x20 ? 1 : 0
			let closeSpace = text.count > open.count + close.count && text[text.count - close.count - 1] == 0x20 ? 1 : 0
			return [(start..<(start + open.count + openSpace), ""), ((end - close.count - closeSpace)..<end, "")]
		}
		return [(start..<start, String(decoding: open, as: UTF8.self) + " "), (end..<end, " " + String(decoding: close, as: UTF8.self))]
	}

	// MARK: Brackets

	private func closing(for open: UInt8) -> UInt8? {
		language?.brackets.first { $0.open == open }?.close
	}

	/// A closing bracket typed on an otherwise blank line moves one level out. Nothing is ever
	/// added that was not typed. False when the character is not such a bracket (the caller
	/// inserts it).
	func typeClosingBracket(_ c: UInt8) -> Bool {
		guard language?.brackets.contains(where: { $0.close == c }) == true,
		      selections.all.allSatisfy(\.isEmpty) else { return false }
		var edits: [(Range<Int>, String)] = []
		for s in selections.all {
			let p = s.head, lineStart = rope.offset(ofLine: rope.line(containing: p))
			let before = rope.bytes(in: lineStart..<p)
			guard !before.isEmpty, before.allSatisfy(EditorBytes.isWhitespace) else { return false }
			var indent = String(decoding: before, as: UTF8.self)
			if indent.hasSuffix("\t") { indent.removeLast() } else { indent = String(indent.dropLast(min(indent.count, max(1, format.indentSize)))) }
			edits.append((lineStart..<p, indent + String(UnicodeScalar(c))))
		}
		let primary = selections.primaryIndex
		apply(ChangeSet(edits), kind: .typing) { cs in
			SelectionSet(edits.map { Selection(caret: cs.map($0.0.upperBound, bias: .after)) }, primary: primary)
		}
		return true
	}

	// MARK: Indentation

	/// Enter: keeps the line's indentation and adds a level after an opening bracket (or ":" in
	/// NEON). Between a bracket pair the closing one moves to its own line.
	/// Return after `/**` above a PHP function fills its doc comment in.
	private func insertDocComment() -> Bool {
		guard language?.name == SyntaxLanguage.php.name, selections.count == 1, selections.primary.isEmpty, rope.byteCount <= 1 << 20 else { return false }
		let line = rope.lineRange(rope.line(containing: caret))
		let text = rope.string(in: line), indent = String(text.prefix { $0 == " " || $0 == "\t" })
		guard text.trimmingCharacters(in: .whitespaces) == "/**", caret >= line.lowerBound + indent.utf8.count + 3 else { return false }
		// The open comment would hide the function from the parser.
		var bytes = rope.bytes(in: 0..<rope.byteCount)
		for at in line { bytes[at] = 0x20 }
		guard let (_, lines) = PHPDocGenerator.comment(at: line.upperBound, in: PHPParser.parse(bytes), below: true) else { return false }
		let first = "\n" + indent + " * "
		apply(ChangeSet([(caret..<line.upperBound, first + lines.map { "\n" + indent + " * " + $0 }.joined() + "\n" + indent + " */")]), kind: .other) { cs in
			SelectionSet(caret: cs.map(line.upperBound, bias: .before))
		}
		return true
	}

	func insertNewlineSmart() {
		if insertDocComment() { return }
		var plans: [(range: Range<Int>, text: String, caret: Int)] = [] // caret: bytes into text
		for s in selections.all {
			let p = s.range.lowerBound
			let lineStart = rope.offset(ofLine: rope.line(containing: p))
			let indent = String(decoding: rope.bytes(in: lineStart..<p).prefix { $0 == 0x20 || $0 == 0x09 }, as: UTF8.self)
			var before = p
			// A comment after a bracket does not hide it.
			while before > lineStart && (EditorBytes.isWhitespace(byte(before: before)) || tokenKind(endingAt: before) == .comment) {
				before -= 1
			}
			let prev = byte(before: before)
			let opens = language?.brackets.contains { $0.open == prev } ?? false
			let deeper = !inStringOrComment(before) && (opens || (language?.indentAfterColon == true && prev == 0x3A))
			var after = s.range.upperBound
			while after < rope.byteCount && byte(at: after) != 0x0A && EditorBytes.isWhitespace(byte(at: after)) { after += 1 }
			let first = "\n" + indent + (deeper ? indentUnit : "")
			if deeper, opens, byte(at: after) == closing(for: prev) {
				plans.append((p..<after, first + "\n" + indent, first.utf8.count))
			} else {
				// Spaces in front of the moved text would add to its indentation.
				let moved = rope.bytes(in: lineStart..<p).contains { !EditorBytes.isWhitespace($0) }
				plans.append((moved ? p..<after : s.range, first, first.utf8.count))
			}
		}
		apply(ChangeSet(plans.map { ($0.range, $0.text) }), kind: .other) { cs in
			SelectionSet(plans.map { Selection(caret: cs.map($0.range.lowerBound, bias: .before) + $0.caret) }, primary: selections.primaryIndex)
		}
	}
}

extension EditorBytes {
	static func isWhitespace(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 || b == 0x0D }
	static func isIdentifier(_ b: UInt8) -> Bool {
		(b | 0x20 >= 0x61 && b | 0x20 <= 0x7A) || b == 0x5F || b >= 0x80 || (b >= 0x30 && b <= 0x39)
	}
}

/// Byte classes for the editor commands (the lexers have their own in Highlight).
enum EditorBytes {}
