import Foundation

/// The declarations of a PHP or Go file as a tree for the Outline panel.
nonisolated public struct FileOutline: Sendable {
	public enum Kind: Sendable { case type, function, method, property, constant }

	public struct Item: Sendable {
		public var name: String
		public var kind: Kind
		/// Byte range of the name in the source.
		public var range: Range<Int>
		public var children: [Item] = []
	}

	/// Nil for files that are neither PHP nor Go.
	public static func items(path: String, source: [UInt8]) -> [Item]? {
		if path.hasSuffix(".php") || path.hasSuffix(".phtml") { return php(source) }
		if path.hasSuffix(".go") { return go(source) }
		return nil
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
}
