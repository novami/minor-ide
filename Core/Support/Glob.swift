import Foundation

/// One compiled glob matched against a whole path, shared by `.gitignore`, file masks,
/// EditorConfig and the language server's watchers. `*`, `?` and `[…]` stay within one
/// folder, `**/` stands for zero or more folders, any other `**` for anything. `\` escapes.
///
/// Patterns come from projects and tools, so matching takes time proportional to pattern
/// length × path length for every pattern. There is no backtracking.
nonisolated public struct Glob: Sendable, Equatable {
	private enum Token: Sendable, Equatable {
		case literal(Unicode.Scalar)
		case one
		case set([ClosedRange<UInt32>], negated: Bool)
		case star, anything, folders
	}

	/// Longer patterns and more alternatives never match.
	static let maxLength = 4096
	static let maxAlternatives = 1024

	private let alternatives: [[Token]]
	/// 0 for a pattern that never matches.
	var alternativeCount: Int { alternatives.count }

	/// `braces`: `{a,b}` and `{1..3}` are alternatives (EditorConfig, language servers).
	/// `anyDepth`: the pattern may start in any folder.
	public init(_ pattern: some StringProtocol, braces: Bool = false, anyDepth: Bool = false) {
		let scalars = Array(pattern.unicodeScalars)
		guard scalars.count <= Self.maxLength else {
			alternatives = []
			return
		}
		let expanded = braces ? Self.expand(scalars) : [scalars]
		alternatives = (expanded ?? []).map { (anyDepth ? [.folders] : []) + Self.tokens($0) }
	}

	public func matches(_ path: some StringProtocol) -> Bool {
		matches(Array(path.unicodeScalars)[...])
	}

	func matches(_ path: ArraySlice<Unicode.Scalar>) -> Bool {
		alternatives.contains { Self.match($0, path) }
	}

	// MARK: Matching

	private static func match(_ tokens: [Token], _ path: ArraySlice<Unicode.Scalar>) -> Bool {
		// Most patterns fail on their first or last literal. No table is needed for that.
		if case .literal(let c)? = tokens.first, path.first != c { return false }
		if case .literal(let c)? = tokens.last, path.last != c { return false }
		let s = Array(path), n = s.count
		// reached[j]: the tokens so far match the first j scalars.
		var reached = [Bool](repeating: false, count: n + 1)
		reached[0] = true
		for token in tokens {
			var next = [Bool](repeating: false, count: n + 1)
			var before = false
			for j in 0...n {
				switch token {
				case .star: next[j] = reached[j] || j > 0 && next[j - 1] && s[j - 1] != "/"
				case .anything: next[j] = reached[j] || j > 0 && next[j - 1]
				case .folders:
					next[j] = reached[j] || j > 0 && before && s[j - 1] == "/"
					before = before || reached[j]
				case .literal(let c): next[j] = j > 0 && reached[j - 1] && s[j - 1] == c
				case .one: next[j] = j > 0 && reached[j - 1] && s[j - 1] != "/"
				case .set(let ranges, let negated):
					next[j] = j > 0 && reached[j - 1] && s[j - 1] != "/" && ranges.contains { $0.contains(s[j - 1].value) } != negated
				}
			}
			guard next.contains(true) else { return false }
			reached = next
		}
		return reached[n]
	}

	// MARK: Parsing

	private static func tokens(_ p: [Unicode.Scalar]) -> [Token] {
		var out: [Token] = []
		var i = 0
		var unclosed = false // no `]` follows an unclosed `[`, so later ones need no search (linear time)
		while i < p.count {
			switch p[i] {
			case "*":
				var end = i + 1
				while end < p.count, p[end] == "*" { end += 1 }
				if end - i == 1 {
					out.append(.star)
				} else if end < p.count, p[end] == "/" {
					out.append(.folders)
					end += 1
				} else {
					out.append(.anything)
				}
				i = end
				continue
			case "?": out.append(.one)
			case "[":
				if !unclosed, let (set, end) = set(p, from: i) {
					out.append(set)
					i = end
					continue
				}
				unclosed = true
				out.append(.literal("["))
			case "\\" where i + 1 < p.count:
				i += 1
				out.append(.literal(p[i]))
			default: out.append(.literal(p[i]))
			}
			i += 1
		}
		return out
	}

	/// `[abc]`, `[a-z]`, `[!x]` starting at `start`, and the index after it, nil when unclosed.
	private static func set(_ p: [Unicode.Scalar], from start: Int) -> (Token, Int)? {
		var i = start + 1
		var negated = false
		if i < p.count, p[i] == "!" || p[i] == "^" {
			negated = true
			i += 1
		}
		var ranges: [ClosedRange<UInt32>] = []
		var first = true
		while i < p.count, p[i] != "]" || first {
			first = false
			if i + 2 < p.count, p[i + 1] == "-", p[i + 2] != "]" {
				if p[i].value <= p[i + 2].value { ranges.append(p[i].value...p[i + 2].value) }
				i += 3
			} else {
				ranges.append(p[i].value...p[i].value)
				i += 1
			}
		}
		guard i < p.count else { return nil }
		return (.set(ranges, negated: negated), i + 1)
	}

	/// Scalars one expansion may read in total.
	private static let maxExpansionWork = 1 << 20

	/// Every pattern without braces that `p` stands for, nil when there are too many or
	/// expanding them costs too much. A `{` without its `}` is a plain character.
	private static func expand(_ p: [Unicode.Scalar]) -> [[Unicode.Scalar]]? {
		var done: [[Unicode.Scalar]] = []
		var pending = [(pattern: p, from: 0)]
		var work = 0
		while let (pattern, from) = pending.popLast() {
			work += pattern.count
			guard work <= maxExpansionWork else { return nil }
			guard let group = group(pattern, from: from) else {
				done.append(pattern)
				continue
			}
			guard done.count + pending.count + group.choices.count <= maxAlternatives else { return nil }
			for choice in group.choices {
				let replaced = Array(pattern[..<group.open]) + choice + Array(pattern[(group.close + 1)...])
				guard replaced.count <= maxLength else { return nil }
				pending.append((replaced, group.open))
			}
		}
		return done
	}

	/// The first complete brace group at or after `from`, found in one pass.
	private static func group(_ p: [Unicode.Scalar], from: Int) -> (open: Int, close: Int, choices: [[Unicode.Scalar]])? {
		var unclosed: [(open: Int, commas: [Int])] = []
		var first: (open: Int, close: Int, commas: [Int])?
		var i = from
		while i < p.count {
			switch p[i] {
			case "\\": i += 1
			case "{": unclosed.append((i, []))
			case "}":
				if let brace = unclosed.popLast(), brace.open < first?.open ?? p.count {
					first = (brace.open, i, brace.commas)
				}
			case "," where !unclosed.isEmpty: unclosed[unclosed.count - 1].commas.append(i)
			default: break
			}
			// No brace before the group found is still waiting for its `}`.
			if first != nil, unclosed.isEmpty { break }
			i += 1
		}
		guard let (open, close, commas) = first else { return nil }
		let cuts = [open] + commas + [close]
		var choices = zip(cuts, cuts.dropFirst()).map { Array(p[($0 + 1)..<$1]) }
		if commas.isEmpty, let numbers = numericRange(choices[0]) { choices = numbers }
		return (open, close, choices)
	}

	/// `1..3` → 1, 2, 3 (small ranges only).
	private static func numericRange(_ s: [Unicode.Scalar]) -> [[Unicode.Scalar]]? {
		let parts = String(String.UnicodeScalarView(s)).components(separatedBy: "..")
		guard parts.count == 2, let a = Int(parts[0]), let b = Int(parts[1]), a <= b,
		      b.subtractingReportingOverflow(a).partialValue < maxAlternatives, !b.subtractingReportingOverflow(a).overflow
		else { return nil }
		return (a...b).map { Array(String($0).unicodeScalars) }
	}
}
