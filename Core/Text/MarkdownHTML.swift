import Foundation

/// Markdown as a page for the preview: headings, paragraphs, lists with tasks, quotes, code, tables,
/// rules, links, images and emphasis. HTML in the text is left out, so nothing in it can run or load.
nonisolated public struct MarkdownHTML {
	/// The source of an image by the path in the text, nil shows its description.
	private let image: (String) -> String?
	private static let maxDepth = 12

	public static func body(_ text: String, image: @escaping (String) -> String? = { _ in nil }) -> String {
		var lines = text.replacing("\r\n", with: "\n").components(separatedBy: "\n")
		// The header of a page (YAML between lines of dashes) is no text.
		if lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") { lines.removeSubrange(0...end) }
		return MarkdownHTML(image: image).blocks(lines[...], depth: 0)
	}

	/// The whole page. The policy forbids scripts and every request.
	public static func page(_ body: String, title: String) -> String {
		"""
		<!DOCTYPE html><html><head><meta charset="utf-8">
		<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:">
		<title>\(escaped(title))</title><style>
		:root { color-scheme: light dark; }
		body { font: 14px/1.6 -apple-system, sans-serif; max-width: 820px; margin: 24px auto; padding: 0 24px; }
		h1, h2 { border-bottom: 1px solid #8884; padding-bottom: .25em; } h1, h2, h3, h4, h5, h6 { line-height: 1.25; margin: 1.4em 0 .6em; }
		code, pre { font: 12.5px/1.5 ui-monospace, monospace; background: #8882; border-radius: 4px; }
		code { padding: .15em .35em; } pre { padding: 12px 14px; overflow-x: auto; } pre code { padding: 0; background: none; }
		blockquote { margin: 0; padding: 0 1em; border-left: 4px solid #8886; color: #888; }
		table { border-collapse: collapse; display: block; overflow-x: auto; } th, td { border: 1px solid #8886; padding: 5px 12px; }
		img { max-width: 100%; } hr { border: 0; border-top: 1px solid #8886; } li.task { list-style: none; margin-left: -1.4em; }
		</style></head><body>\(body)</body></html>
		"""
	}

	private init(image: @escaping (String) -> String?) { self.image = image }

	// MARK: Blocks

	private func blocks(_ lines: ArraySlice<String>, depth: Int) -> String {
		guard depth < Self.maxDepth else { return "<p>" + Self.escaped(lines.joined(separator: " ")) + "</p>" }
		var out = "", paragraph: [String] = []
		func flush() {
			guard !paragraph.isEmpty else { return }
			let text = inline(paragraph.map(Self.withBreak).joined(separator: "\n"))
			if !text.allSatisfy(\.isWhitespace) { out += "<p>" + text.replacing("\u{E002}", with: "<br>") + "</p>\n" }
			paragraph = []
		}
		var i = lines.startIndex
		while i < lines.endIndex {
			let line = lines[i], trimmed = line.trimmingCharacters(in: .whitespaces)
			if trimmed.isEmpty {
				flush()
				i += 1
			} else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~"), let fence = trimmed.prefixMatch(of: #/(`{3,}|~{3,})\s*([^`\s]*)[^`]*$/#) {
				flush()
				let marker = String(fence.1), indent = line.prefix { $0 == " " }.count
				var code: [String] = []
				i += 1
				while i < lines.endIndex, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(marker) {
					code.append(String(lines[i].dropFirst(min(indent, lines[i].prefix { $0 == " " }.count))))
					i += 1
				}
				i += 1
				out += "<pre><code>" + Self.escaped(code.joined(separator: "\n")) + "</code></pre>\n"
			} else if trimmed.hasPrefix("#"), let heading = trimmed.wholeMatch(of: #/(#{1,6})\s+(.*?)\s*#*/#) {
				flush()
				out += self.heading(String(heading.2), level: heading.1.count)
				i += 1
			} else if !paragraph.isEmpty, trimmed.allSatisfy({ $0 == "=" }) || trimmed.allSatisfy({ $0 == "-" }) {
				let text = paragraph.joined(separator: " ")
				paragraph = []
				out += heading(text, level: trimmed.first == "=" ? 1 : 2)
				i += 1
			} else if Self.isRule(trimmed) {
				flush()
				out += "<hr>\n"
				i += 1
			} else if trimmed.hasPrefix(">") {
				flush()
				var quoted: [String] = []
				while i < lines.endIndex, case let next = lines[i].trimmingCharacters(in: .whitespaces), !next.isEmpty {
					quoted.append(next.hasPrefix(">") ? String(next.dropFirst(next.hasPrefix("> ") ? 2 : 1)) : next)
					i += 1
				}
				out += "<blockquote>" + blocks(quoted[...], depth: depth + 1) + "</blockquote>\n"
			} else if Self.marker(line) != nil {
				flush()
				out += list(lines, &i, depth: depth)
			} else if trimmed.contains("|"), i + 1 < lines.endIndex, Self.isTableRule(lines[i + 1]) {
				flush()
				out += table(lines, &i)
			} else if paragraph.isEmpty, line.hasPrefix("    ") || line.hasPrefix("\t") {
				var code: [String] = []
				while i < lines.endIndex, lines[i].hasPrefix("    ") || lines[i].hasPrefix("\t") {
					code.append(String(lines[i].dropFirst(lines[i].hasPrefix("\t") ? 1 : 4)))
					i += 1
				}
				out += "<pre><code>" + Self.escaped(code.joined(separator: "\n")) + "</code></pre>\n"
			} else {
				paragraph.append(String(line.drop { $0 == " " || $0 == "\t" }))
				i += 1
			}
		}
		flush()
		return out
	}

	/// Two spaces or a backslash at the end break the line.
	private static func withBreak(_ line: String) -> String {
		if line.hasSuffix("\\") { return line.dropLast() + "\u{E002}" }
		guard line.hasSuffix("  ") else { return line }
		return String(line.reversed().drop { $0 == " " }.reversed()) + "\u{E002}"
	}

	private func heading(_ text: String, level: Int) -> String {
		let id = text.lowercased().filter { $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" || $0 == "_" }.replacing(" ", with: "-")
		return "<h\(level) id=\"\(Self.escaped(id))\">" + inline(text) + "</h\(level)>\n"
	}

	/// The indentation, width and kind of a list marker.
	private static func marker(_ line: String) -> (indent: Int, width: Int, isOrdered: Bool, start: String)? {
		guard let first = line.first(where: { $0 != " " && $0 != "\t" }), "-*+".contains(first) || first.isNumber else { return nil }
		guard let match = line.prefixMatch(of: #/([ \t]*)([-*+]|(\d{1,9})[.)])([ \t]+|$)/#) else { return nil }
		return (match.1.count, match.1.count + match.2.count + 1, match.3 != nil, match.3.map(String.init) ?? "")
	}

	private func list(_ lines: ArraySlice<String>, _ i: inout Int, depth: Int) -> String {
		guard let first = Self.marker(lines[i]) else { return "" }
		var items: [[String]] = [], isLoose = false
		while i < lines.endIndex {
			let line = lines[i]
			let indent = line.prefix { $0 == " " || $0 == "\t" }.count
			if let marker = Self.marker(line), marker.indent <= first.indent + 1 {
				guard marker.isOrdered == first.isOrdered, marker.indent >= first.indent else { break }
				items.append([String(line.dropFirst(marker.width))])
			} else if line.allSatisfy(\.isWhitespace) {
				// Goes on when more of the list follows.
				guard let next = lines[i...].first(where: { !$0.allSatisfy(\.isWhitespace) }) else { break }
				let nextIndent = next.prefix { $0 == " " || $0 == "\t" }.count
				let marker = Self.marker(next)
				guard nextIndent > first.indent || marker.map({ $0.isOrdered == first.isOrdered && $0.indent == first.indent }) == true else { break }
				if nextIndent <= first.indent + 1 { isLoose = true }
				items[items.count - 1].append("")
			} else if indent > first.indent {
				let own = min(indent, line.hasPrefix("\t") ? 1 : first.width)
				items[items.count - 1].append(String(line.dropFirst(own)))
			} else if items.last?.last?.isEmpty == false {
				items[items.count - 1].append(line)
			} else {
				break
			}
			i += 1
		}
		let tag = first.isOrdered ? "ol" : "ul"
		var out = "<\(tag)" + (first.isOrdered && first.start != "1" ? " start=\"\(first.start)\"" : "") + ">\n"
		for var item in items {
			var open = "<li>"
			if let task = item[0].prefixMatch(of: #/\[([ xX])\]\s+/#) {
				open = "<li class=\"task\"><input type=\"checkbox\" disabled\(task.1 == " " ? "" : " checked")> "
				item[0] = String(item[0][task.range.upperBound...])
			}
			var body = blocks(item[...], depth: depth + 1)
			// An item of one paragraph stands without it.
			if !isLoose, body.hasPrefix("<p>"), let end = body.range(of: "</p>\n") {
				body = String(body[body.index(body.startIndex, offsetBy: 3)..<end.lowerBound] + body[end.upperBound...])
			}
			out += open + body + "</li>\n"
		}
		return out + "</\(tag)>\n"
	}

	/// `---`, `* * *` or `___`.
	private static func isRule(_ line: String) -> Bool {
		guard let mark = line.first, "*-_".contains(mark) else { return false }
		return line.allSatisfy { $0 == mark || $0 == " " || $0 == "\t" } && line.count { $0 == mark } >= 3
	}

	private static func isTableRule(_ line: String) -> Bool {
		line.contains("-") && line.allSatisfy { "|:- \t".contains($0) } && line.wholeMatch(of: #/\s*\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)*\|?\s*/#) != nil
	}

	private func table(_ lines: ArraySlice<String>, _ i: inout Int) -> String {
		func cells(_ line: String) -> [String] {
			var text = line.trimmingCharacters(in: .whitespaces).replacing("\\|", with: "\u{E003}")
			if text.hasPrefix("|") { text.removeFirst() }
			if text.hasSuffix("|") { text.removeLast() }
			return text.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces).replacing("\u{E003}", with: "|") }
		}
		let head = cells(lines[i])
		let sides = cells(lines[i + 1]).map { $0.hasSuffix(":") ? ($0.hasPrefix(":") ? "center" : "right") : "" }
		func row(_ values: [String], _ tag: String) -> String {
			"<tr>" + head.indices.map { at in
				let side = at < sides.count && !sides[at].isEmpty ? " style=\"text-align: \(sides[at])\"" : ""
				return "<\(tag)\(side)>" + (at < values.count ? inline(values[at]) : "") + "</\(tag)>"
			}.joined() + "</tr>\n"
		}
		var out = "<table>\n" + row(head, "th")
		i += 2
		while i < lines.endIndex, lines[i].contains("|"), !lines[i].allSatisfy(\.isWhitespace) {
			out += row(cells(lines[i]), "td")
			i += 1
		}
		return out + "</table>\n"
	}

	// MARK: Inside a paragraph

	/// Compiled once, `NSRegularExpression` is many times faster here than `Regex`.
	private enum Pattern {
		static func make(_ pattern: String) -> NSRegularExpression? { try? NSRegularExpression(pattern: pattern, options: .dotMatchesLineSeparators) }
		static let code = make(#"(`+)(.+?)\1(?!`)"#), escape = make(#"\\([!-/:-@\[-`{-~])"#), address = make(#"<((?:https?://|mailto:)[^\s<>]+)>"#)
		static let picture = make(#"<img\s[^<>]*>"#), source = make(#"\ssrc="([^"]*)""#), alternative = make(#"\salt="([^"]*)""#)
		static let comment = make("<!--.*?-->"), tag = make("</?[A-Za-z][^<>]*>"), image = make(#"!\[([^\]]*)\]\(([^)\s]+)[^)]*\)"#)
		static let link = make(#"\[((?:[^\[\]]|\[[^\[\]]*\])*)\]\(([^)\s]+)[^)]*\)"#)
		static let web = make("(?<![\\w\"=/])https?://[^\\s<>\"'\u{E000}]+[^\\s<>\"'.,;:!?)\u{E000}]")
		static let strong = make(#"(\*\*|__)(?=\S)(.+?)(?<=\S)\1"#), emphasis = make(#"(?<![\w*])([*_])(?=[^\s*_])(.+?)(?<=\S)\1(?![\w*])"#)
		static let deleted = make(#"(~~)(?=\S)(.+?)(?<=\S)~~"#), piece = make("\u{E000}(\\d+)\u{E001}")
	}

	/// Replaces the matches when the text has the `sign` they start with. `body` gets the groups, the whole match first.
	private func replace(_ text: String, _ sign: Character, _ pattern: NSRegularExpression?, _ body: ([String]) -> String) -> String {
		guard text.contains(sign), let pattern else { return text }
		let source = text as NSString
		var out = "", end = 0
		for match in pattern.matches(in: text, range: NSRange(location: 0, length: source.length)) {
			out += source.substring(with: NSRange(location: end, length: match.range.location - end))
			out += body((0..<match.numberOfRanges).map { match.range(at: $0).location == NSNotFound ? "" : source.substring(with: match.range(at: $0)) })
			end = match.range.upperBound
		}
		return end == 0 ? text : out + source.substring(from: end)
	}

	private func inline(_ text: String) -> String {
		// A paragraph this long is no prose, and marks without their end would be looked for again and again.
		guard text.utf8.count <= 20_000 else { return Self.escaped(text) }
		// Finished pieces wait outside the text, so that nothing is read twice.
		var done: [String] = []
		func keep(_ html: String) -> String {
			done.append(html)
			return "\u{E000}\(done.count - 1)\u{E001}"
		}
		func attribute(_ pattern: NSRegularExpression?, of tag: String) -> String {
			let source = tag as NSString
			return pattern?.firstMatch(in: tag, range: NSRange(location: 0, length: source.length)).map { source.substring(with: $0.range(at: 1)) } ?? ""
		}
		var out = text.filter { !("\u{E000}"..."\u{E001}").contains($0) }
		out = replace(out, "`", Pattern.code) { keep("<code>" + Self.escaped($0[2].trimmingCharacters(in: .whitespaces)) + "</code>") }
		out = replace(out, "\\", Pattern.escape) { keep(Self.escaped($0[1])) }
		out = replace(out, "<", Pattern.address) { keep(link($0[1], text: Self.escaped($0[1]))) }
		// The tag many read-me files use for a size or a dark version.
		out = replace(out, "<", Pattern.picture) { match in
			let alt = attribute(Pattern.alternative, of: match[0])
			return image(attribute(Pattern.source, of: match[0])).map { keep("<img alt=\"\(Self.escaped(alt))\" src=\"\(Self.escaped($0))\">") } ?? ""
		}
		out = replace(out, "<", Pattern.comment) { _ in "" }
		out = replace(out, "<", Pattern.tag) { _ in "" }
		out = Self.escaped(out)
		func plain(_ target: String) -> String { target.replacing("&amp;", with: "&") }
		out = replace(out, "!", Pattern.image) { match in
			guard let source = image(plain(match[2])) else { return "[" + match[1] + "]" }
			return keep("<img alt=\"\(match[1])\" src=\"\(Self.escaped(source))\">")
		}
		out = replace(out, "[", Pattern.link) { match in
			keep(opening(plain(match[2]))) + match[1] + keep("</a>")
		}
		out = replace(out, ":", Pattern.web) { keep(link(plain($0[0]), text: $0[0])) }
		for (sign, pattern, tag) in [("*", Pattern.strong, "strong"), ("_", Pattern.strong, "strong"), ("*", Pattern.emphasis, "em"),
		                             ("_", Pattern.emphasis, "em"), ("~", Pattern.deleted, "del")] as [(Character, NSRegularExpression?, String)] {
			out = replace(out, sign, pattern) { "<\(tag)>\($0[2])</\(tag)>" }
		}
		// A piece may hold another one, as code in the text of a link.
		for _ in 0..<4 { out = replace(out, "\u{E000}", Pattern.piece) { Int($0[1]).flatMap { done.indices.contains($0) ? done[$0] : nil } ?? "" } }
		return out
	}

	private func link(_ target: String, text: String) -> String { opening(target) + text + "</a>" }

	private func opening(_ target: String) -> String {
		let scheme = target.prefixMatch(of: #/([A-Za-z][A-Za-z0-9+.\-]*):/#)?.1.lowercased()
		guard scheme == nil || ["http", "https", "mailto"].contains(scheme) else { return "<a>" }
		return "<a href=\"" + Self.escaped(target) + "\">"
	}

	static func escaped(_ text: some StringProtocol) -> String {
		String(text).replacing("&", with: "&amp;").replacing("<", with: "&lt;").replacing(">", with: "&gt;").replacing("\"", with: "&quot;")
	}
}
