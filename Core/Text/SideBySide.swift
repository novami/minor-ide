/// Layout of two texts for a side-by-side comparison. Rows line up the two columns (a side
/// without a line there gets a gap), blocks are the runs of changed rows.
nonisolated public enum SideBySide {
	public struct Block: Sendable, Equatable {
		public var old: Range<Int>
		public var new: Range<Int>
	}

	public struct Row: Sendable, Equatable {
		/// Line index in the old and the new text, nil for a gap.
		public var old: Int?
		public var new: Int?
		/// Index into `blocks`, nil for an unchanged row.
		public var block: Int?
	}

	public static func layout(_ a: [String], _ b: [String]) -> (rows: [Row], blocks: [Block]) {
		var rows: [Row] = [], blocks: [Block] = []
		var pending: Block?
		func flush() {
			guard let block = pending else { return }
			let index = blocks.count
			for k in 0..<max(block.old.count, block.new.count) {
				rows.append(Row(old: k < block.old.count ? block.old.lowerBound + k : nil,
				                new: k < block.new.count ? block.new.lowerBound + k : nil, block: index))
			}
			blocks.append(block)
			pending = nil
		}
		for run in LineDiff.diff(a, b) {
			if run.kind == .equal {
				flush()
				for k in 0..<run.old.count { rows.append(Row(old: run.old.lowerBound + k, new: run.new.lowerBound + k, block: nil)) }
			} else if var block = pending {
				block.old = block.old.lowerBound..<run.old.upperBound
				block.new = block.new.lowerBound..<run.new.upperBound
				pending = block
			} else {
				pending = Block(old: run.old, new: run.new)
			}
		}
		flush()
		return (rows, blocks)
	}

	/// The new lines with one block put back as it was in the old text.
	public static func revert(_ block: Block, old: [String], new: [String]) -> [String] {
		var result = new
		result.replaceSubrange(block.new, with: old[block.old])
		return result
	}

	/// The changed words of two paired lines, as UTF-16 ranges in each of them.
	public static func changedRanges(_ a: String, _ b: String) -> (old: [Range<Int>], new: [Range<Int>]) {
		let ta = tokens(a), tb = tokens(b)
		var old: [Range<Int>] = [], new: [Range<Int>] = []
		func add(_ list: inout [Range<Int>], _ tokens: [(text: String, range: Range<Int>)], _ r: Range<Int>) {
			guard !r.isEmpty else { return }
			let range = tokens[r.lowerBound].range.lowerBound..<tokens[r.upperBound - 1].range.upperBound
			if let last = list.last, last.upperBound == range.lowerBound { list[list.count - 1] = last.lowerBound..<range.upperBound } else { list.append(range) }
		}
		for run in LineDiff.diff(ta.map(\.text), tb.map(\.text)) where run.kind != .equal {
			add(&old, ta, run.old)
			add(&new, tb, run.new)
		}
		return (old, new)
	}

	/// Words, runs of blanks and single other characters, with UTF-16 offsets.
	static func tokens(_ s: String) -> [(text: String, range: Range<Int>)] {
		var out: [(String, Range<Int>)] = []
		var current = "", start = 0, offset = 0, kind = -1
		func flush() { if !current.isEmpty { out.append((current, start..<offset)) } }
		for c in s {
			let k = c.isLetter || c.isNumber || c == "_" ? 0 : (c.isWhitespace ? 1 : 2)
			if k == kind && k != 2 {
				current.append(c)
			} else {
				flush()
				current = String(c); start = offset; kind = k
			}
			offset += String(c).utf16.count
		}
		flush()
		return out
	}
}
