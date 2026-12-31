import AppKit

/// Server documentation as styled text: code blocks in the editor font with syntax colours,
/// prose with inline Markdown (code, emphasis, links), headings in bold, tags of doc comments coloured.
@MainActor
enum MarkupText {
	static var textFont: NSFont { .systemFont(ofSize: NSFont.smallSystemFontSize + 1) }

	static func attributed(_ markup: Markup, codeFont: NSFont, appearance: NSAppearance) -> NSAttributedString {
		let out = NSMutableAttributedString()
		append(markup.blocks, to: out, codeFont: codeFont, appearance: appearance)
		return out
	}

	/// Adds the blocks below what is there.
	static func append(_ blocks: [MarkupBlock], to out: NSMutableAttributedString, codeFont: NSFont, appearance: NSAppearance) {
		for (i, block) in blocks.enumerated() {
			let part: NSMutableAttributedString
			switch block {
			case .code(let code, let language):
				part = NSMutableAttributedString(attributedString: self.code(code, language: language, font: codeFont, appearance: appearance))
				part.addAttribute(.paragraphStyle, value: lines, range: NSRange(location: 0, length: part.length))
			case .plain(let text):
				// One word before the code is the namespace or the package, else it is the comment of the declaration above.
				let isOrigin = if i + 1 < blocks.count, case .code = blocks[i + 1] { !text.contains(where: \.isWhitespace) } else { false }
				part = NSMutableAttributedString(attributedString: isOrigin
					? NSAttributedString(string: text, attributes: [.font: textFont, .foregroundColor: NSColor.secondaryLabelColor])
					: comment(text, appearance: appearance))
			case .markdown(let text): part = NSMutableAttributedString(attributedString: prose(text, codeFont: codeFont))
			}
			guard part.length > 0 else { continue }
			if out.length > 0 {
				out.append(NSAttributedString(string: "\n", attributes: [.font: textFont]))
				let first = (part.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
				let style = NSMutableParagraphStyle()
				style.setParagraphStyle(part.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle ?? gap)
				style.paragraphSpacingBefore = 8
				part.addAttribute(.paragraphStyle, value: style, range: first)
			}
			out.append(part)
		}
	}

	/// Space between paragraphs, and a little between lines.
	private static let gap: NSParagraphStyle = {
		let style = NSMutableParagraphStyle()
		style.paragraphSpacing = 6
		style.lineSpacing = 2
		return style
	}()

	private static let lines: NSParagraphStyle = {
		let style = NSMutableParagraphStyle()
		style.lineSpacing = 2
		return style
	}()

	static func color(_ kind: TokenKind, _ appearance: NSAppearance, in colors: CodeColors = EditorView.codeColors) -> NSColor? {
		let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
		return colors.theme(dark: isDark).rgba(kind).map { NSColor(srgbRed: $0.0, green: $0.1, blue: $0.2, alpha: $0.3) }
	}

	/// The text of a doc comment. In lines like `@param int $id The number.` the tag, type and variable are coloured.
	static func comment(_ text: String, appearance: NSAppearance) -> NSAttributedString {
		let out = NSMutableAttributedString(string: text, attributes: [.font: textFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: lines])
		let mono = NSFont.monospacedSystemFont(ofSize: textFont.pointSize - 1, weight: .regular)
		for tag in text.matches(of: /(?m)^@[\w\-]+/) {
			var kinds = [(tag.range, TokenKind.keyword)]
			let line = text[tag.range.upperBound...].prefix { $0 != "\n" }
			// A type may contain spaces inside of brackets.
			var depth = 0
			let rest = line.drop { $0 == " " || $0 == "\t" }
			let word = rest.prefix { character in
				if "<({[".contains(character) { depth += 1 }
				if ">)}]".contains(character) { depth -= 1 }
				return depth > 0 || !character.isWhitespace
			}
			let hasType = ["@param", "@return", "@var", "@throws", "@property", "@property-read", "@property-write"].contains(text[tag.range])
			if hasType, !word.isEmpty, !word.hasPrefix("$") { kinds.append((word.startIndex..<word.endIndex, .type)) }
			if let variable = line.firstMatch(of: /\$\w+/) { kinds.append((variable.range, .variable)) }
			for (range, kind) in kinds {
				var attributes: [NSAttributedString.Key: Any] = [.font: mono]
				if let color = color(kind, appearance) { attributes[.foregroundColor] = color }
				out.addAttributes(attributes, range: NSRange(range, in: text))
			}
		}
		return out
	}

	/// The first function, the one a description is about, is bold.
	static func code(
		_ code: String, language: String?, font: NSFont, appearance: NSAppearance, isNameBold: Bool = true, colors: CodeColors = EditorView.codeColors
	) -> NSAttributedString {
		let plain: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
		guard let language, let lexer = Languages.language(forPath: "x." + language.lowercased())?.lexer else {
			return NSAttributedString(string: code, attributes: plain)
		}
		let bytes = Array(code.utf8)
		let out = NSMutableAttributedString()
		var done = 0
		// Appends bytes up to `end` (scalar boundaries: tokens never split a character).
		func append(_ end: Int, _ color: NSColor?, isBold: Bool = false) {
			guard end > done else { return }
			var attrs = plain
			if let color { attrs[.foregroundColor] = color }
			if isBold { attrs[.font] = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
			out.append(NSAttributedString(string: String(decoding: bytes[done..<end], as: UTF8.self), attributes: attrs))
			done = end
		}
		var state = LexState.start, tokens: [Token] = [], lineStart = 0, hasName = false
		// Without the opening tag it would be HTML.
		if language.lowercased() == "php", !code.contains("<?") { lexer.lex(Array("<?php".utf8)[...], state: &state, tokens: &tokens) }
		while lineStart <= bytes.count {
			let end = bytes[lineStart...].firstIndex(of: 0x0A) ?? bytes.count
			tokens.removeAll(keepingCapacity: true)
			lexer.lex(Array(bytes[lineStart..<end])[...], state: &state, tokens: &tokens)
			for t in tokens {
				let start = lineStart + t.start
				guard start >= done else { continue }
				append(start, nil)
				let isName = isNameBold && t.kind == .function && !hasName
				if isName { hasName = true }
				append(min(start + t.length, end), color(t.kind, appearance, in: colors), isBold: isName)
			}
			lineStart = end + 1
		}
		append(bytes.count, nil)
		return out
	}

	/// Paragraphs split by blank lines. Inside a paragraph lines join with a space except list
	/// items. Lines indented by four spaces or a tab are code.
	static func prose(_ text: String, codeFont: NSFont) -> NSAttributedString {
		let out = NSMutableAttributedString()
		let mono = NSFont.monospacedSystemFont(ofSize: textFont.pointSize - 1, weight: .regular)
		var paragraph = ""
		func flush() {
			guard !paragraph.isEmpty else { return }
			if out.length > 0 { out.append(NSAttributedString(string: "\n", attributes: [.font: textFont, .paragraphStyle: gap])) }
			out.append(inline(paragraph, mono: mono))
			paragraph = ""
		}
		for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
			let line = raw.trimmingCharacters(in: .whitespaces)
			if line.isEmpty {
				flush()
			} else if raw.hasPrefix("    ") || raw.hasPrefix("\t") {
				if !paragraph.isEmpty, !paragraph.hasPrefix("    ") { flush() }
				// An indented block stays one paragraph of code lines.
				paragraph += (paragraph.isEmpty ? "" : "\n") + "    " + line
			} else if let heading = Self.heading(line) {
				flush()
				paragraph = "**" + heading + "**"
				flush()
			} else if paragraph.isEmpty || Self.isListItem(line) || paragraph.hasPrefix("    ") {
				if paragraph.hasPrefix("    ") { flush() }
				paragraph += (paragraph.isEmpty ? "" : "\n") + line
			} else {
				paragraph += " " + line
			}
		}
		flush()
		return out
	}

	private static func heading(_ line: String) -> String? {
		let hashes = line.prefix(while: { $0 == "#" })
		guard (1...6).contains(hashes.count), line.dropFirst(hashes.count).first == " " else { return nil }
		return line.dropFirst(hashes.count + 1).trimmingCharacters(in: .whitespaces)
	}

	private static func isListItem(_ line: String) -> Bool {
		if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") { return true }
		let digits = line.prefix(while: \.isNumber)
		return !digits.isEmpty && (line.dropFirst(digits.count).hasPrefix(". ") || line.dropFirst(digits.count).hasPrefix(") "))
	}

	/// Inline Markdown of one paragraph, an indented code paragraph is plain monospaced text.
	private static func inline(_ text: String, mono: NSFont) -> NSAttributedString {
		if text.hasPrefix("    ") {
			let code = text.split(separator: "\n").map { $0.dropFirst(4) }.joined(separator: "\n")
			return NSAttributedString(string: code, attributes: [.font: mono, .foregroundColor: NSColor.labelColor, .paragraphStyle: gap])
		}
		let base: [NSAttributedString.Key: Any] = [.font: textFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: gap]
		guard let parsed = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace,
		                                                                        failurePolicy: .returnPartiallyParsedIfPossible)) else {
			return NSAttributedString(string: text, attributes: base)
		}
		let out = NSMutableAttributedString()
		for run in parsed.runs {
			var attrs = base
			let intent = run.inlinePresentationIntent ?? []
			if intent.contains(.code) {
				attrs[.font] = mono
			} else {
				var traits: NSFontDescriptor.SymbolicTraits = []
				if intent.contains(.stronglyEmphasized) { traits.insert(.bold) }
				if intent.contains(.emphasized) { traits.insert(.italic) }
				if !traits.isEmpty {
					attrs[.font] = NSFont(descriptor: textFont.fontDescriptor.withSymbolicTraits(traits), size: textFont.pointSize) ?? textFont
				}
			}
			if intent.contains(.strikethrough) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
			if let link = run.link { attrs[.link] = link }
			out.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attrs))
		}
		return out
	}
}
