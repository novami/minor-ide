import Foundation

/// Documentation of a declaration as written in its source: the signature and the doc comment.
nonisolated public enum PHPHover {
	private static let maxSignature = 1000
	/// A longer signature written on one line gets a line for each parameter.
	private static let maxLine = 60
	/// Declarations of one name shown at once (conditional declarations, copies).
	private static let maxShown = 3

	/// Blocks describing `declarations`. `source` returns the current text of a listed file, `manual` the
	/// page of a built-in declaration.
	static func markup(for declarations: [PHPIndex.Declaration], manual: (PHPIndex.Declaration) -> PHPManual.Page? = { _ in nil },
	                   source: (String) -> [UInt8]?) -> Markup? {
		var blocks: [MarkupBlock] = []
		var seen: Set<String> = []
		var trees: [String: PHPSyntaxTree] = [:]
		for declaration in declarations where seen.count < maxShown {
			if trees[declaration.path] == nil, let text = source(declaration.path) {
				trees[declaration.path] = PHPParser.parse(text)
			}
			guard let tree = trees[declaration.path],
			      let first = tree.tokens.firstIndex(where: { $0.start == declaration.symbol.range.lowerBound }) else { continue }
			// A member that only a class's doc comment declares is shown as its tag.
			let isDocumented = tree.tokens[first].kind == .docComment
			let signature = isDocumented ? tag(of: declaration.symbol, in: tree) : signature(of: declaration.symbol, from: first, in: tree)
			let comment = isDocumented ? nil : docComment(before: first, in: tree)
			guard !signature.isEmpty, seen.insert(signature + "\n" + (comment ?? "")).inserted else { continue }
			// The namespace tells apart names that read the same.
			let parts = declaration.symbol.name.split(separator: "\\")
			if parts.count > 1 { blocks.append(.plain(parts.dropLast().joined(separator: "\\"))) }
			blocks.append(.code(signature, language: "php"))
			if let comment { blocks.append(.plain(comment)) }
			if let page = manual(declaration) {
				if let description = page.description { blocks.append(.plain(description)) }
				blocks.append(.markdown("[\(page.url.absoluteString)](\(page.url.absoluteString))"))
			}
		}
		return blocks.isEmpty ? nil : Markup(blocks: blocks)
	}

	/// The line of the doc comment naming the member.
	private static func tag(of symbol: PHPSymbol, in tree: PHPSyntaxTree) -> String {
		let name = Int(symbol.nameRange.lowerBound)
		guard name < tree.source.count else { return "" }
		let start = tree.source[..<name].lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
		let end = tree.source[name...].firstIndex(of: 0x0A) ?? tree.source.count
		var line = String(decoding: tree.source[start..<end], as: UTF8.self).drop { " \t*/".contains($0) }
		if line.hasSuffix("*/") { line = line.dropLast(2) }
		return line.trimmingCharacters(in: .whitespaces)
	}

	/// The source from the declaration's start up to its body, without attributes.
	private static func signature(of symbol: PHPSymbol, from first: Int, in tree: PHPSyntaxTree) -> String {
		var i = first
		var depth = 0
		// Leading attribute groups.
		while i < tree.tokens.count, tree.tokens[i].kind == .attrOpen {
			repeat {
				let token = tree.tokens[i]
				if token.kind == .attrOpen || tree.text(of: token) == "[" { depth += 1 }
				if tree.text(of: token) == "]" { depth -= 1 }
				i += 1
			} while i < tree.tokens.count && depth > 0
			while i < tree.tokens.count, tree.tokens[i].isTrivia { i += 1 }
		}
		guard i < tree.tokens.count else { return "" }
		let start = Int(tree.tokens[i].start)
		var end = start
		depth = 0
		var breaks: [Int] = [] // the opening parenthesis, commas and the closing one of the parameters
		var isClosed = false
		while i < tree.tokens.count, tree.tokens[i].start < symbol.range.upperBound {
			let token = tree.tokens[i]
			if token.kind == .op || token.kind == .attrOpen {
				let text = tree.text(of: token)
				if depth == 0, text == "{" || text == ";" { break }
				if text == "(" || text == "[" || token.kind == .attrOpen { depth += 1 }
				if !isClosed, depth == 1 {
					if text == "(" && breaks.isEmpty || text == "," && !breaks.isEmpty { breaks.append(Int(token.end)) }
					if text == ")", !breaks.isEmpty {
						breaks.append(Int(token.start))
						isClosed = true
					}
				}
				if text == ")" || text == "]" { depth -= 1 }
			}
			if !token.isTrivia { end = Int(token.end) }
			i += 1
		}
		let cut = end - start > maxSignature
		var text = String(decoding: tree.source[start..<(cut ? start + maxSignature : end)], as: UTF8.self)
		// Continuation lines lose the indentation of the declaration.
		let lineStart = tree.source[..<start].lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
		let indent = String(decoding: tree.source[lineStart..<start].prefix { $0 == 0x20 || $0 == 0x09 }, as: UTF8.self)
		if !indent.isEmpty { text = text.replacingOccurrences(of: "\n" + indent, with: "\n") }
		if cut { text += " …" }
		if !cut, isClosed, breaks.count > 2, end - start > maxLine, !text.contains("\n") {
			let ends = [start] + breaks + [end]
			let parts = zip(ends, ends.dropFirst()).map { String(decoding: tree.source[$0..<$1], as: UTF8.self) }
			text = parts[0] + "\n\t" + parts[1..<(parts.count - 1)].map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n\t")
				+ "\n" + parts[parts.count - 1]
		}
		return symbol.kind == .constant && !text.hasPrefix("const") ? "const " + text : text
	}

	/// The text of the doc comment right before a declaration.
	private static func docComment(before first: Int, in tree: PHPSyntaxTree) -> String? {
		var i = first - 1
		while i >= 0 {
			let token = tree.tokens[i]
			if token.kind == .docComment { return clean(tree.text(of: token)) }
			// `const` stands between the comment and the first global constant.
			guard token.isTrivia || tree.text(of: token).lowercased() == "const" else { return nil }
			i -= 1
		}
		return nil
	}

	/// The text of a comment without its stars.
	static func clean(_ comment: String) -> String? {
		var body = comment.dropFirst(3)
		if body.hasSuffix("*/") { body = body.dropLast(2) }
		let lines = body.textLines.map { line -> String in
			var rest = line.drop { $0 == " " || $0 == "\t" }
			if rest.first == "*" { rest = rest.dropFirst() }
			if rest.first == " " { rest = rest.dropFirst() }
			return String(rest)
		}
		let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
		return text.isEmpty ? nil : text
	}
}
