/// Class names in an expression that gives the value of a `class` attribute: `n:class` and tags of Latte, `:class` of Vue.
/// Only values that can become a class count, not those that are compared or passed to a function.
nonisolated struct ClassExpression {
	enum Language { case latte, script }

	private enum Kind { case string, word, value, sign }

	private struct Piece {
		let kind: Kind
		let range: Range<Int>
		var text = ""
	}

	/// What the brackets around a place hold.
	private struct Frame {
		enum Kind { case list, object, other }

		let kind: Kind
		/// After `:` in an object or `=>` in an array.
		var isValue = false
		/// How many names there were before it.
		let count: Int
	}

	private static let comparisons: Set<String> = ["==", "===", "!=", "!==", "<", ">", "<=", ">=", "<=>", "in", "instanceof", "case"]
	/// A name may follow these, and stand before those.
	private static let before: Set<String> = ["?", ":", "?:", "??", "||", "&&", ",", "[", "(", "{"]
	private static let after: Set<String> = [":", ",", "]", ")", "}", "|", "??", "||", "?:"]
	static let constants: Set<String> = ["true", "false", "null", "undefined", "and", "or", "not", "xor"]

	private let source: [UInt8]
	private let language: Language
	private var pieces: [Piece] = []
	private(set) var names: [ClassName] = []

	/// `bare`: words without quotes are strings, as in `n:class`.
	init(_ source: [UInt8], in range: Range<Int>, language: Language, bare: Bool = false) {
		self.source = source
		self.language = language
		read(range, bare: bare)
		classify(bare: bare)
	}

	private mutating func read(_ range: Range<Int>, bare: Bool) {
		var i = range.lowerBound
		while i < range.upperBound {
			let byte = source[i], start = i
			if byte.isASCIISpace {
				i += 1
			} else if byte == UInt8(ascii: "'") || byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "`") {
				i += 1
				while i < range.upperBound, source[i] != byte { i += source[i] == UInt8(ascii: "\\") ? 2 : 1 }
				i = min(i, range.upperBound)
				pieces.append(Piece(kind: .string, range: start + 1..<i, text: String(UnicodeScalar(byte))))
				i += 1
			} else if byte == UInt8(ascii: "$") || PHPCompletion.isWord(byte) || bare && byte == UInt8(ascii: "-") && i + 1 < range.upperBound && source[i + 1] != UInt8(ascii: ">") {
				i += 1
				while i < range.upperBound, PHPCompletion.isWord(source[i]) || source[i] == UInt8(ascii: "$")
					|| bare && byte != UInt8(ascii: "$") && source[i] == UInt8(ascii: "-") && !(i + 1 < range.upperBound && source[i + 1] == UInt8(ascii: ">")) { i += 1 }
				let isName = !(0x30...0x39).contains(byte) && byte != UInt8(ascii: "$")
				pieces.append(Piece(kind: isName ? .word : .value, range: start..<i, text: isName ? String(decoding: source[start..<i], as: UTF8.self) : ""))
			} else {
				let sign = ["===", "!==", "<=>", "?->", "==", "!=", "<=", ">=", "??", "?:", "?.", "||", "&&", "=>", "->", "::", "..."].first {
					source[i..<range.upperBound].starts(with: $0.utf8)
				} ?? String(UnicodeScalar(byte))
				i += sign.utf8.count
				pieces.append(Piece(kind: .sign, range: start..<i, text: sign))
			}
		}
	}

	private mutating func classify(bare: Bool) {
		let root = Frame(kind: .list, count: 0), joining = language == .latte ? "." : "+"
		var frames = [root]
		for (index, piece) in pieces.enumerated() {
			let last = index > 0 ? pieces[index - 1] : nil, next = index + 1 < pieces.count ? pieces[index + 1] : nil
			let frame = frames[frames.count - 1]
			let before = last?.kind == .sign || Self.comparisons.contains(last?.text ?? "") && last?.kind == .word ? last?.text : last == nil ? nil : ""
			let after = next?.kind == .sign || Self.comparisons.contains(next?.text ?? "") && next?.kind == .word ? next?.text : next == nil ? nil : ""
			switch piece.kind {
			case .sign:
				switch piece.text {
				case "(", "[", "{":
					// Behind a value it is a call or an index.
					let isCall = last.map { $0.kind != .sign || [")", "]", "}"].contains($0.text) } ?? false
					let isKey = piece.text == "[" && frame.kind == .object && !frame.isValue
					let kind: Frame.Kind = isCall || frame.kind == .other || frame.isValue ? .other
						: isKey ? .list : frame.kind == .object ? .other : piece.text == "{" ? (language == .script ? .object : .other) : .list
					frames.append(Frame(kind: kind, count: names.count))
				case ")", "]", "}":
					guard frames.count > 1 else { continue }
					let closed = frames.removeLast()
					// `['a', 'b'].includes(x)`
					if let after, [".", "?.", "[", "->", "?->"].contains(after) && !(after == "." && language == .latte) || Self.comparisons.contains(after) {
						names.removeSubrange(closed.count...)
					}
				case ",": frames[frames.count - 1].isValue = false
				case ":" where frame.kind == .object: frames[frames.count - 1].isValue = true
				case "=>" where frame.kind == .list: frames[frames.count - 1].isValue = true
				default: break
				}
			case .string, .word:
				guard !frame.isValue, frame.kind != .other else { continue }
				if frame.kind == .object {
					guard before == "{" || before == ",", [":", ",", "}", nil].contains(after) else { continue }
				} else {
					guard piece.kind == .string || bare && !Self.constants.contains(piece.text.lowercased()) else { continue }
					let isJoined = before == joining, joinsNext = after == joining
					guard isJoined || before == nil || Self.before.contains(before ?? ""),
					      joinsNext || after == nil || Self.after.contains(after ?? "") || after == "=>" && language == .latte else { continue }
					if piece.kind == .string {
						add(piece, joinedBefore: isJoined, joinedAfter: joinsNext)
						continue
					}
				}
				if piece.kind == .string { add(piece) } else { names.append(ClassName(text: piece.text, range: piece.range, isBare: true, isShorthand: frame.kind == .object && after != ":")) }
			case .value: break
			}
		}
	}

	private mutating func add(_ piece: Piece, joinedBefore: Bool = false, joinedAfter: Bool = false) {
		let holes: ClassWords.Holes = piece.text == "`" ? .template : language == .latte && piece.text == "\"" ? .php : .none
		names += ClassWords.names(source, in: piece.range, holes: holes, joinedBefore: joinedBefore, joinedAfter: joinedAfter)
	}
}
