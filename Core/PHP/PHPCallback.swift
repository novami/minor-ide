import Foundation


/// A callback as a doc comment describes it: `callable(int $id, string ...$names): bool`.
nonisolated struct PHPCallback: Equatable {
	/// As written, on one line.
	let parameters: [String]
	let returns: String?
	/// The text after the tag.
	let summary: String?

	/// From the `@param` of a function.
	init?(parameter name: String, in comment: String) { self.init(comment, tag: "param", name: name) }

	/// From the `@var` of a property, or the `@param` of the constructor that declares it.
	init?(property: PHPSymbol, in source: [UInt8]) {
		let tree = PHPParser.parse(source), start = property.nameRange.lowerBound
		var node = 0, chain = [0]
		while let next = tree.children(of: node).first(where: { child in
			let first = Int(tree.nodes[child].firstToken), end = Int(tree.nodes[child].endToken)
			return first < end && tree.tokens[first].start <= start && start < tree.tokens[end - 1].end
		}) {
			node = next
			chain.append(next)
		}
		func comment(_ kind: PHPNodeKind) -> String? {
			chain.last { tree.nodes[$0].kind == kind }.flatMap { tree.docComment(before: Int(tree.nodes[$0].firstToken)) }.map { tree.text(of: tree.tokens[$0]) }
		}
		let name = String(property.name.drop { $0 == "$" })
		if let own = (comment(.parameter) ?? comment(.property)).flatMap({ PHPCallback($0, tag: "var", name: nil) }) {
			self = own
		} else if chain.contains(where: { tree.nodes[$0].kind == .parameter }), let given = comment(.method).flatMap({ PHPCallback(parameter: name, in: $0) }) {
			self = given
		} else {
			return nil
		}
	}

	private init?(_ comment: String, tag: String, name: String?) {
		guard let text = PHPHover.clean(comment) else { return nil }
		for start in ["@" + tag, "@phpstan-" + tag, "@psalm-" + tag] {
			for found in text.ranges(of: start + " ") where found.lowerBound == text.startIndex || text[text.index(before: found.lowerBound)].isWhitespace {
				if let callback = PHPCallback(Array(text[found.upperBound...].utf8), name: name) {
					self = callback
					return
				}
			}
		}
		return nil
	}

	/// Reads `type $name description`, without a name `type description`.
	private init?(_ text: [UInt8], name: String?) {
		func isWord(_ at: Int) -> Bool { text.indices.contains(at) && PHPCompletion.isWord(text[at]) }
		func string(_ range: Range<Int>) -> String {
			String(decoding: text[range], as: UTF8.self).split(whereSeparator: \.isWhitespace).joined(separator: " ")
		}
		var at = 0, depth = 0, opened: Int?
		// The brackets of the callback, which itself is not inside of an array.
		while at < text.count, opened == nil {
			switch text[at] {
			case UInt8(ascii: "<"), UInt8(ascii: "{"): depth += 1
			case UInt8(ascii: ">"), UInt8(ascii: "}"): depth -= 1
			case UInt8(ascii: "$"), UInt8(ascii: "@"): if depth == 0 { return nil }
			case UInt8(ascii: "(") where depth == 0:
				var word = at
				while isWord(word - 1) { word -= 1 }
				if ["callable", "closure"].contains(string(word..<at).lowercased()) { opened = at }
			default: break
			}
			at += 1
		}
		guard opened != nil else { return nil }
		var parameters: [String] = [], start = at
		depth = 0
		while at < text.count, depth >= 0 {
			switch text[at] {
			case UInt8(ascii: "("), UInt8(ascii: "<"), UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
			case UInt8(ascii: ")"), UInt8(ascii: ">"), UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1
			case UInt8(ascii: "@"): return nil
			default: break
			}
			if depth < 0 || depth == 0 && text[at] == UInt8(ascii: ",") {
				let parameter = string(start..<at)
				if !parameter.isEmpty { parameters.append(parameter) }
				start = at + 1
			}
			at += 1
		}
		guard depth < 0 else { return nil }
		// The type it returns ends with a space outside of brackets.
		var returned: String?, next = at
		while next < text.count, text[next].isASCIISpace { next += 1 }
		if next < text.count, text[next] == UInt8(ascii: ":") {
			next += 1
			while next < text.count, text[next].isASCIISpace { next += 1 }
			at = next
			depth = 0
			while at < text.count, depth > 0 || !text[at].isASCIISpace {
				if "(<{[".utf8.contains(text[at]) { depth += 1 }
				if ")>}]".utf8.contains(text[at]) { depth -= 1 }
				if depth < 0 { break }
				at += 1
			}
			returned = string(next..<at)
		}
		var rest = at
		if let name {
			// The variable of this tag, what is before it still belongs to the type.
			while rest < text.count, text[rest] != UInt8(ascii: "$"), text[rest] != UInt8(ascii: "@") { rest += 1 }
			let end = rest + 1 + name.utf8.count
			guard end <= text.count, text[rest] == UInt8(ascii: "$"), text[(rest + 1)..<end].elementsEqual(name.utf8), !isWord(end) else { return nil }
			rest = end
		} else {
			while rest < text.count, !text[rest].isASCIISpace { rest += 1 }
		}
		let description = String(decoding: text[rest...], as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).enumerated()
			.prefix { $0.offset == 0 || !$0.element.isEmpty && !$0.element.hasPrefix("@") }.map(\.element).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
		self.parameters = parameters
		returns = returned.flatMap { $0.isEmpty ? nil : $0 }
		summary = description.isEmpty || description.hasPrefix("@") ? nil : description
	}
}
