import Foundation

/// The class names in the selectors of CSS, SCSS and Less.
nonisolated struct StyleSheet: Sendable {
	struct Name: Sendable, Equatable {
		/// Without the dot and backslashes.
		let name: String
		/// Without the dot, of the part after `&` for `&__title`.
		let range: Range<Int>
		let role: Role
		/// In `:global()` or `:deep()`, so a scoped style of a component means it for others too.
		var leavesScope = false
		/// What `&` stands for in `&__title`.
		var parent: String?
	}

	/// How much the rule is about the class, the first is the best place to jump to.
	enum Role: Int, Sendable, Comparable {
		/// `.btn {`
		case own
		/// The same in `@media`.
		case conditional
		/// `.card .btn:hover {`
		case styled
		/// `.btn .icon {`, `:not(.btn)`
		case mentioned
		/// `@extend .btn`
		case extended

		static func < (a: Role, b: Role) -> Bool { a.rawValue < b.rawValue }
	}

	private struct Block {
		/// The classes that `&` stands for.
		var parents: [String]
		/// In `@media` and similar.
		var isConditional: Bool
		var isNested: Bool
	}

	private(set) var names: [Name] = []
	/// What is known of `.icon-#{$name}` and `&-#{$size}`.
	private(set) var starts: [Name] = []
	private let source: [UInt8]

	/// `lineComments`: `//` starts a comment, as in SCSS.
	init(_ source: [UInt8], in range: Range<Int>? = nil, lineComments: Bool = false) {
		self.source = source
		let range = range ?? 0..<source.count
		var blocks: [Block] = [], start = range.lowerBound, i = start, depth = 0
		/// A comment before a rule is not a part of it.
		func skipped(_ end: Int) -> Int {
			if source[start..<i].allSatisfy(\.isASCIISpace) { start = end }
			return end
		}
		while i < range.upperBound {
			switch source[i] {
			case UInt8(ascii: "/") where i + 1 < range.upperBound && source[i + 1] == UInt8(ascii: "*"):
				i = skipped(Self.commentEnd(source, from: i, to: range.upperBound))
				continue
			case UInt8(ascii: "/") where lineComments && depth == 0 && i + 1 < range.upperBound && source[i + 1] == UInt8(ascii: "/"):
				i = skipped(source[i..<range.upperBound].firstIndex(of: 0x0A) ?? range.upperBound)
				continue
			case UInt8(ascii: "\""), UInt8(ascii: "'"):
				i = Self.stringEnd(source, from: i, to: range.upperBound)
				continue
			case UInt8(ascii: "\\"): i += 1
			case UInt8(ascii: "("): depth += 1
			case UInt8(ascii: ")"): depth = max(0, depth - 1)
			case UInt8(ascii: "#") where i + 1 < range.upperBound && source[i + 1] == UInt8(ascii: "{"):
				i = source[i..<range.upperBound].firstIndex(of: UInt8(ascii: "}")) ?? range.upperBound
			case UInt8(ascii: "{") where depth == 0:
				let outer = blocks.last ?? Block(parents: [], isConditional: false, isNested: false)
				let first = source[start..<i].first { !$0.isASCIISpace }
				if first == UInt8(ascii: "@") {
					blocks.append(Block(parents: outer.parents, isConditional: true, isNested: outer.isNested))
				} else {
					blocks.append(Block(parents: selector(start..<i, in: outer), isConditional: outer.isConditional, isNested: true))
				}
				start = i + 1
			case UInt8(ascii: ";") where depth == 0:
				extend(start..<i)
				start = i + 1
			case UInt8(ascii: "}"):
				extend(start..<i)
				_ = blocks.popLast()
				(depth, start) = (0, i + 1)
			default: break
			}
			i += 1
		}
	}

	private mutating func extend(_ range: Range<Int>) {
		guard let at = source[range].firstIndex(where: { !$0.isASCIISpace }), source[at..<range.upperBound].starts(with: "@extend".utf8) else { return }
		_ = selector(at + 7..<range.upperBound, in: Block(parents: [], isConditional: false, isNested: false), role: .extended)
	}

	/// Adds the classes of a selector and returns those that `&` in its block stands for.
	private mutating func selector(_ range: Range<Int>, in outer: Block, role: Role? = nil) -> [String] {
		var parents: [String] = []
		/// Those of the part between commas, and where its last compound starts.
		var part: [(name: Name, depth: Int)] = [], partStart = range.lowerBound, compound = 0
		var depth = 0, i = range.lowerBound, isBetween = false
		/// The depths inside `:global(` and `:deep(`.
		var leaving: [Int] = []
		func finish(_ end: Int) {
			let text = source[partStart..<end].trimmed
			let last = part.last { $0.depth == leaving.count || $0.depth == 0 }?.name.name
			for (index, found) in part.enumerated() {
				var name = found.name
				if role == nil {
					let isAlone = part.count == 1 && text == partRange(name.range)
					let isSubject = index >= compound && (found.depth == 0 || name.leavesScope)
					name = Name(name: name.name, range: name.range, role: isAlone && !outer.isNested ? (outer.isConditional ? .conditional : .own)
						: isAlone && source[name.range.lowerBound] == UInt8(ascii: "&") ? .own : isSubject ? .styled : .mentioned, leavesScope: name.leavesScope, parent: name.parent)
				}
				names.append(name)
			}
			if part.isEmpty, source[partStart..<end].contains(UInt8(ascii: "&")) { parents += outer.parents } else if let last { parents.append(last) }
			(part, partStart, compound, isBetween) = ([], end + 1, 0, false)
		}
		/// With the dot of the class.
		func partRange(_ range: Range<Int>) -> Range<Int> {
			source[range.lowerBound] == UInt8(ascii: "&") ? range : range.lowerBound - 1..<range.upperBound
		}
		while i < range.upperBound {
			let byte = source[i]
			switch byte {
			case UInt8(ascii: "/") where i + 1 < range.upperBound && source[i + 1] == UInt8(ascii: "*"):
				let end = Self.commentEnd(source, from: i, to: range.upperBound)
				if source[partStart..<i].allSatisfy(\.isASCIISpace) { partStart = end }
				i = end
				continue
			case UInt8(ascii: "/") where i + 1 < range.upperBound && source[i + 1] == UInt8(ascii: "/"):
				i = source[i..<range.upperBound].firstIndex(of: 0x0A) ?? range.upperBound
				if part.isEmpty { partStart = i }
				continue
			case UInt8(ascii: "\""), UInt8(ascii: "'"):
				i = Self.stringEnd(source, from: i, to: range.upperBound)
				continue
			case UInt8(ascii: "("):
				depth += 1
				if [":global", ":deep", ":slotted"].contains(where: { source[range.lowerBound..<i].hasSuffix($0) }) { leaving.append(depth) }
			case UInt8(ascii: ")"):
				if leaving.last == depth { leaving.removeLast() }
				depth = max(0, depth - 1)
			case UInt8(ascii: ",") where depth == 0: finish(i)
			case UInt8(ascii: " "), UInt8(ascii: "\n"), UInt8(ascii: "\t"), UInt8(ascii: ">"), UInt8(ascii: "+"), UInt8(ascii: "~"):
				if depth == leaving.count { isBetween = true }
				i += 1
				continue
			case UInt8(ascii: "."), UInt8(ascii: "&"):
				if isBetween { (compound, isBetween) = (part.count, false) }
				let isSuffix = byte == UInt8(ascii: "&"), from = i + 1
				let end = Self.nameEnd(source, from: from, to: range.upperBound)
				let first = from < end ? source[from] : 0
				let isStart = end + 1 < range.upperBound && source[end] == UInt8(ascii: "#") && source[end + 1] == UInt8(ascii: "{")
				if isStart, end > from {
					let text = Self.unescaped(source[from..<end])
					starts += isSuffix ? outer.parents.map { Name(name: $0 + text, range: i..<end, role: .styled, parent: $0) } : [Name(name: text, range: from..<end, role: .styled)]
				}
				// Not `.5` of a keyframe, nor `.#{$name}` whose name is not known.
				guard end > from, isSuffix || !(0x30...0x39).contains(first), !isStart else {
					i = max(end, i + 1)
					continue
				}
				let text = Self.unescaped(source[from..<end])
				for parent in isSuffix ? outer.parents.map(Optional.some) : [nil] {
					part.append((Name(name: (parent ?? "") + text, range: isSuffix ? i..<end : from..<end, role: role ?? .styled, leavesScope: !leaving.isEmpty, parent: parent), depth))
				}
				i = end
				continue
			default:
				if isBetween { (compound, isBetween) = (part.count, false) }
			}
			i += 1
		}
		finish(range.upperBound)
		return parents
	}

	static func nameEnd(_ source: [UInt8], from start: Int, to limit: Int) -> Int {
		var end = start
		while end < limit {
			if source[end] == UInt8(ascii: "\\"), end + 1 < limit { end += 2 } else if isName(source[end]) { end += 1 } else { break }
		}
		return end
	}

	/// A character of a class name written without a backslash.
	static func isName(_ byte: UInt8) -> Bool { PHPCompletion.isWord(byte) || byte == UInt8(ascii: "-") }

	/// `md\:flex` is the class `md:flex`.
	private static func unescaped(_ name: ArraySlice<UInt8>) -> String {
		var bytes: [UInt8] = [], isEscaped = false
		for byte in name {
			if byte == UInt8(ascii: "\\"), !isEscaped { isEscaped = true } else { (isEscaped, _) = (false, bytes.append(byte)) }
		}
		return String(decoding: bytes, as: UTF8.self)
	}

	private static func commentEnd(_ source: [UInt8], from start: Int, to limit: Int) -> Int {
		var i = start + 2
		while i + 1 < limit {
			if source[i] == UInt8(ascii: "*"), source[i + 1] == UInt8(ascii: "/") { return i + 2 }
			i += 1
		}
		return limit
	}

	/// After the closing quote. A string never goes on to the next line.
	private static func stringEnd(_ source: [UInt8], from start: Int, to limit: Int) -> Int {
		var i = start + 1
		while i < limit, source[i] != 0x0A {
			if source[i] == source[start] { return i + 1 }
			i += source[i] == UInt8(ascii: "\\") ? 2 : 1
		}
		return min(i, limit)
	}
}

nonisolated private extension ArraySlice<UInt8> {
	/// The range without white space around.
	var trimmed: Range<Int> {
		guard let from = firstIndex(where: { !$0.isASCIISpace }), let to = lastIndex(where: { !$0.isASCIISpace }) else { return startIndex..<startIndex }
		return from..<to + 1
	}

	func hasSuffix(_ text: String) -> Bool { suffix(text.utf8.count).elementsEqual(text.utf8) }
}
