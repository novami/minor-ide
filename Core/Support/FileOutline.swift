import Foundation

/// The declarations of a file as a tree for the Outline panel.
nonisolated public struct FileOutline: Sendable {
	public enum Kind: Sendable { case type, function, method, property, constant }

	public struct Item: Sendable {
		public var name: String
		public var kind: Kind
		/// Byte range of the name in the source.
		public var range: Range<Int>
		public var children: [Item] = []
	}

	/// Nil for files of other languages.
	public static func items(path: String, source: [UInt8]) -> [Item]? {
		switch Languages.language(forPath: path)?.name {
		case SyntaxLanguage.php.name: php(source)
		case SyntaxLanguage.go.name: go(source)
		case SyntaxLanguage.javascript.name: ScriptOutline.items(source, isTest: JSTests.isTestFile(path.split(separator: "/").last.map(String.init) ?? path))
		case SyntaxLanguage.vue.name: ScriptOutline.vue(source)
		case SyntaxLanguage.latte.name: latte(source)
		case SyntaxLanguage.css.name: css(source)
		default: nil
		}
	}

	static func php(_ source: [UInt8]) -> [Item] {
		PHPSymbolCollector.symbols(in: PHPParser.parse(source)).map { item($0) }
	}

	private static func item(_ symbol: PHPSymbol) -> Item {
		let kind: Kind = switch symbol.kind {
		case .classType, .interfaceType, .traitType, .enumType: .type
		case .function: .function
		case .method: .method
		case .property: .property
		case .constant, .classConstant, .enumCase: .constant
		}
		// Namespaced names show only their last part.
		let name = symbol.name.split(separator: "\\").last.map(String.init) ?? symbol.name
		return Item(name: name, kind: kind, range: Int(symbol.nameRange.lowerBound)..<Int(symbol.nameRange.upperBound),
		            children: symbol.members.map { item($0) })
	}

	/// Top-level `func`, `type`, `const` and `var` by their first word on a line. Methods are
	/// listed under their receiver type when that type is in the file.
	static func go(_ source: [UInt8]) -> [Item] {
		var items: [Item] = []
		var methods: [(receiver: String, item: Item)] = []
		var offset = 0
		var block: String?
		for line in source.split(separator: 10, omittingEmptySubsequences: false) {
			defer { offset += line.count + 1 }
			let text = String(decoding: line, as: UTF8.self)
			let indent = text.prefix { $0 == " " || $0 == "\t" }.utf8.count
			let words = text.dropFirst(indent).split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "(" }).map(String.init)
			if let current = block {
				if text.hasPrefix(")") { block = nil; continue }
				guard indent > 0, let name = words.first, name.first?.isLetter == true || name.first == "_" else { continue }
				items.append(Item(name: name, kind: current == "const" ? .constant : .property, range: offset + indent..<offset + indent + name.utf8.count))
				continue
			}
			guard indent == 0, let keyword = words.first else { continue }
			switch keyword {
			case "func":
				guard let item = goFunction(text, offset: offset) else { continue }
				if let receiver = item.receiver { methods.append((receiver, item.item)) } else { items.append(item.item) }
			case "type", "const", "var":
				let opens = text.hasSuffix("(")
				if opens { block = keyword; continue }
				guard words.count > 1 else { continue }
				let name = words[1]
				let from = text.index(text.startIndex, offsetBy: keyword.count)
				let start = offset + (text.range(of: name, range: from..<text.endIndex).map { text.utf8.distance(from: text.startIndex, to: $0.lowerBound) } ?? 0)
				let kind: Kind = keyword == "type" ? .type : keyword == "const" ? .constant : .property
				items.append(Item(name: name, kind: kind, range: start..<start + name.utf8.count))
			default: break
			}
		}
		for (receiver, method) in methods {
			if let index = items.firstIndex(where: { $0.kind == .type && $0.name == receiver }) {
				items[index].children.append(method)
			} else {
				items.append(method)
			}
		}
		return items
	}

	private static func goFunction(_ text: String, offset: Int) -> (item: Item, receiver: String?)? {
		var rest = text.dropFirst(4).drop(while: { $0 == " " })
		var receiver: String?
		if rest.first == "(", let close = rest.firstIndex(of: ")") {
			let parts = rest[rest.index(after: rest.startIndex)..<close].split(separator: " ")
			receiver = parts.last.map { String($0.drop(while: { $0 == "*" })) }
			rest = rest[rest.index(after: close)...]
		}
		let trimmed = rest.drop(while: { $0 == " " })
		let name = trimmed.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
		guard !name.isEmpty else { return nil }
		let start = offset + text.utf8.distance(from: text.startIndex, to: name.startIndex)
		return (Item(name: String(name), kind: receiver == nil ? .function : .method, range: start..<start + name.utf8.count), receiver)
	}

	// MARK: Templates and styles

	/// Blocks, definitions and snippets, inside of those that hold them.
	static func latte(_ source: [UInt8]) -> [Item] {
		let template = LatteTemplate(source: source)
		func item(_ kind: String, _ range: Range<Int>) -> Item? {
			var words = LatteNavigation.words(source[range])
			if words.count > 1, !words[0].quoted, words[0].text == "local" { words.removeFirst() }
			guard let first = words.first, let name = LatteBlocks.literal(first, before: words.dropFirst().first)?.withoutHash else { return nil }
			return Item(name: name.text, kind: kind == "define" ? .function : kind == "block" ? .type : .property, range: name.range)
		}
		var found: [(item: Item, end: Int)] = [], open: [(name: String, index: Int?)] = []
		for tag in template.tags where LatteBlocks.makers.contains(tag.name) || tag.closing && tag.name.isEmpty || LatteTemplate.paired.contains(tag.name) {
			if tag.closing {
				guard let at = tag.name.isEmpty ? open.indices.last : open.lastIndex(where: { $0.name == tag.name }) else { continue }
				if let index = open[at].index { found[index].end = tag.range.lowerBound }
				open.removeSubrange(at...)
			} else {
				let made = LatteBlocks.makers.contains(tag.name) ? item(tag.name, tag.arguments) : nil
				// One that is never closed holds nothing.
				if let made { found.append((made, made.range.upperBound)) }
				if !tag.void { open.append((tag.name, made == nil ? nil : found.count - 1)) }
			}
		}
		for attribute in template.attributes {
			let kind = attribute.name.split(separator: "-").last.map(String.init) ?? ""
			if LatteBlocks.makers.contains(kind), let made = item(kind, attribute.value) { found.append((made, made.range.upperBound)) }
		}
		return nested(found.sorted { $0.item.range.lowerBound < $1.item.range.lowerBound })
	}

	/// Rules by their selectors, with those inside of them.
	static func css(_ source: [UInt8]) -> [Item] {
		var found: [(item: Item, end: Int)] = [], open: [Int?] = []
		var state = LexState.start, start = 0
		/// Where the text before the next bracket starts, without comments.
		var name: Range<Int>?
		let lexer = CSSLexer()
		while start <= source.count {
			let end = source[start...].firstIndex(of: 0x0A) ?? source.count
			var tokens: [Token] = []
			lexer.lex(source[start..<end], state: &state, tokens: &tokens)
			var skipped = tokens.lazy.filter { [.comment, .string, .escape].contains($0.kind) }.map { ($0.kind, (start + $0.start)..<(start + $0.end)) }.makeIterator()
			var skip = skipped.next(), i = start
			while i < end {
				if let (kind, range) = skip, range.contains(i) {
					if kind != .comment { name = (name?.lowerBound ?? i)..<range.upperBound }
					i = range.upperBound
					skip = skipped.next()
					continue
				}
				switch source[i] {
				case UInt8(ascii: "{") where i > start && source[i - 1] == UInt8(ascii: "#"):
					// `#{$name}` of SCSS is a part of the selector.
					i = source[i..<end].firstIndex(of: UInt8(ascii: "}")) ?? end - 1
					name = (name?.lowerBound ?? i)..<i + 1
					while let (_, range) = skip, range.lowerBound <= i { skip = skipped.next() }
				case UInt8(ascii: "{"):
					if let name {
						let text = String(decoding: source[name], as: UTF8.self).split(whereSeparator: \.isWhitespace).joined(separator: " ")
						found.append((Item(name: text, kind: text.hasPrefix("@") ? .function : .type, range: name), source.count))
					}
					open.append(name == nil ? nil : found.count - 1)
					name = nil
				case UInt8(ascii: "}"):
					if let last = open.popLast(), let index = last { found[index].end = i }
					name = nil
				case UInt8(ascii: ";"): name = nil
				case let byte where !byte.isASCIISpace: name = (name?.lowerBound ?? i)..<i + 1
				default: break
				}
				i += 1
			}
			start = end + 1
		}
		return nested(found)
	}

	/// Puts every item into the last one before it that has not ended yet.
	private static func nested(_ found: [(item: Item, end: Int)]) -> [Item] {
		var next = 0
		func items(until end: Int) -> [Item] {
			var result: [Item] = []
			while next < found.count, found[next].item.range.lowerBound < end {
				var item = found[next].item
				let own = found[next].end
				next += 1
				item.children = items(until: own)
				result.append(item)
			}
			return result
		}
		return items(until: .max)
	}
}
