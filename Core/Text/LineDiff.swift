/// Line diff (Myers, O((N+M)·D) time, O(N+M) memory): the shortest edit script between two
/// line lists, as runs of equal, deleted and inserted lines. Between two equal runs the
/// deletion comes first. Very different texts (D over `maxEdits`) fall back to "replace everything".
nonisolated public enum LineDiff {
	public enum Kind: Sendable, Equatable { case equal, delete, insert }

	public struct Run: Sendable, Equatable {
		public var kind: Kind
		public var old: Range<Int>
		public var new: Range<Int>
	}

	public static func diff<T: Hashable>(_ a: [T], _ b: [T], maxEdits: Int = 20_000) -> [Run] {
		// Lines as small integers make comparisons cheap.
		var ids: [T: Int] = [:]
		func id(_ line: T) -> Int {
			if let known = ids[line] { return known }
			ids[line] = ids.count
			return ids.count - 1
		}
		var search = Search(a: a.map(id), b: b.map(id), maxEdits: maxEdits)
		guard search.compare(0..<a.count, 0..<b.count) else {
			return runs(equal: [], oldCount: a.count, newCount: b.count)
		}
		return runs(equal: search.equal, oldCount: a.count, newCount: b.count)
	}

	/// The runs of a script given by its equal stretches, in order. All the rest is deleted or inserted.
	private static func runs(equal: [(old: Int, new: Int, length: Int)], oldCount: Int, newCount: Int) -> [Run] {
		var runs: [Run] = []
		var i = 0, j = 0
		func skip(to old: Int, _ new: Int) {
			if old > i { runs.append(Run(kind: .delete, old: i..<old, new: j..<j)) }
			if new > j { runs.append(Run(kind: .insert, old: old..<old, new: j..<new)) }
			i = old
			j = new
		}
		for stretch in equal {
			skip(to: stretch.old, stretch.new)
			i += stretch.length
			j += stretch.length
			let old = stretch.old..<i, new = stretch.new..<j
			if let last = runs.last, last.kind == .equal {
				runs[runs.count - 1] = Run(kind: .equal, old: last.old.lowerBound..<i, new: last.new.lowerBound..<j)
			} else {
				runs.append(Run(kind: .equal, old: old, new: new))
			}
		}
		skip(to: oldCount, newCount)
		return runs
	}

	/// The divide and conquer form of the algorithm: find the stretch of equal lines in the
	/// middle of a shortest script, then solve both sides of it.
	private struct Search {
		let a: [Int], b: [Int]
		let maxEdits: Int
		var equal: [(old: Int, new: Int, length: Int)] = []
		/// The furthest point on each diagonal, searching from the start and from the end.
		private var forward: [Int], backward: [Int]
		private let offset: Int

		init(a: [Int], b: [Int], maxEdits: Int) {
			self.a = a
			self.b = b
			self.maxEdits = maxEdits
			offset = min((a.count + b.count + 1) / 2, (maxEdits + 1) / 2) + 1
			forward = [Int](repeating: 0, count: 2 * offset + 1)
			backward = forward
		}

		/// False when the two ranges need more than `maxEdits` edits.
		mutating func compare(_ old: Range<Int>, _ new: Range<Int>) -> Bool {
			var a0 = old.lowerBound, a1 = old.upperBound, b0 = new.lowerBound, b1 = new.upperBound
			while a0 < a1 && b0 < b1 && a[a0] == b[b0] { a0 += 1; b0 += 1 }
			if a0 > old.lowerBound { equal.append((old.lowerBound, new.lowerBound, a0 - old.lowerBound)) }
			while a0 < a1 && b0 < b1 && a[a1 - 1] == b[b1 - 1] { a1 -= 1; b1 -= 1 }
			if a0 == a1 || b0 == b1 {
				guard (a1 - a0) + (b1 - b0) <= maxEdits else { return false }
			} else {
				guard let middle = middle(a0..<a1, b0..<b1), compare(a0..<middle.old, b0..<middle.new) else { return false }
				if middle.length > 0 { equal.append(middle) }
				guard compare((middle.old + middle.length)..<a1, (middle.new + middle.length)..<b1) else { return false }
			}
			if a1 < old.upperBound { equal.append((a1, b1, old.upperBound - a1)) }
			return true
		}

		private mutating func middle(_ old: Range<Int>, _ new: Range<Int>) -> (old: Int, new: Int, length: Int)? {
			let n = old.count, m = new.count, delta = n - m, odd = delta & 1 != 0
			forward[offset + 1] = 0
			backward[offset + 1] = 0
			for d in 0...min((n + m + 1) / 2, offset - 1) {
				for k in stride(from: -d, through: d, by: 2) {
					var x = (k == -d || (k != d && forward[offset + k - 1] < forward[offset + k + 1]))
						? forward[offset + k + 1] : forward[offset + k - 1] + 1
					let start = x
					while x < n && x - k < m && a[old.lowerBound + x] == b[new.lowerBound + x - k] { x += 1 }
					forward[offset + k] = x
					if odd && abs(delta - k) < d && x + backward[offset + delta - k] >= n {
						guard 2 * d - 1 <= maxEdits else { return nil }
						return (old.lowerBound + start, new.lowerBound + start - k, x - start)
					}
				}
				for k in stride(from: -d, through: d, by: 2) {
					var x = (k == -d || (k != d && backward[offset + k - 1] < backward[offset + k + 1]))
						? backward[offset + k + 1] : backward[offset + k - 1] + 1
					let start = x
					while x < n && x - k < m && a[old.upperBound - 1 - x] == b[new.upperBound - 1 - x + k] { x += 1 }
					backward[offset + k] = x
					if !odd && abs(delta - k) <= d && x + forward[offset + delta - k] >= n {
						guard 2 * d <= maxEdits else { return nil }
						return (old.upperBound - x, new.upperBound - x + k, x - start)
					}
				}
			}
			return nil
		}
	}

	/// Unified diff text (`-`/`+`/space prefixes, @@ hunk headers, `context` lines around).
	public static func unified(_ a: [String], _ b: [String], context: Int = 3) -> [(prefix: Character, text: String)] {
		let runs = diff(a, b)
		var out: [(Character, String)] = []
		var hunk: [(Character, String)] = []
		var hunkOld = 0, hunkNew = 0, oldCount = 0, newCount = 0
		func flush() {
			guard hunk.contains(where: { $0.0 != " " }) else { hunk = []; return }
			out.append(("@", "@@ -\(hunkOld + 1),\(oldCount) +\(hunkNew + 1),\(newCount) @@"))
			out += hunk
			hunk = []
		}
		for (index, run) in runs.enumerated() {
			switch run.kind {
			case .equal:
				let lines = Array(a[run.old])
				let isFirst = index == 0, isLast = index == runs.count - 1
				if lines.count > context * 2 || isFirst || isLast {
					if !isFirst { // tail context of the hunk before
						for l in lines.prefix(context) { hunk.append((" ", l)); oldCount += 1; newCount += 1 }
						flush()
					}
					if !isLast { // head context of the next hunk
						let head = lines.suffix(context)
						hunkOld = run.old.upperBound - head.count
						hunkNew = run.new.upperBound - head.count
						oldCount = head.count
						newCount = head.count
						hunk = head.map { (" ", $0) }
					}
				} else {
					for l in lines { hunk.append((" ", l)); oldCount += 1; newCount += 1 }
				}
			case .delete:
				if hunk.isEmpty && oldCount == 0 && newCount == 0 { hunkOld = run.old.lowerBound; hunkNew = run.new.lowerBound }
				for l in a[run.old] { hunk.append(("-", l)); oldCount += 1 }
			case .insert:
				if hunk.isEmpty && oldCount == 0 && newCount == 0 { hunkOld = run.old.lowerBound; hunkNew = run.new.lowerBound }
				for l in b[run.new] { hunk.append(("+", l)); newCount += 1 }
			}
		}
		flush()
		return out
	}
}
