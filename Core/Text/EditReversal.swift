/// Takes edits of a text back, also when other places of it changed since.
nonisolated public enum EditReversal {
	public typealias Edit = (range: Range<Int>, text: String)

	/// What turns the text after `edits` (sorted, not overlapping) into `before`.
	public static func inverse(of edits: [Edit], before: Rope) -> [Edit] {
		var shift = 0
		return edits.map { edit in
			let start = edit.range.lowerBound + shift, count = edit.text.utf8.count
			shift += count - edit.range.count
			return (start..<start + count, before.string(in: edit.range))
		}
	}

	/// The `inverse` edits of `after` moved to where their places are in `current`. Nil when one of them was changed,
	/// or continued by something that makes it another word.
	public static func moved(_ inverse: [Edit], after: Rope, current: Rope) -> [Edit]? {
		if same(after, current) { return inverse }
		let changes = changes(from: after, to: current)
		var result: [Edit] = []
		for edit in inverse {
			var shift = 0
			for change in changes {
				if change.range.upperBound <= edit.range.lowerBound {
					if change.range.upperBound == edit.range.lowerBound, let last = change.new.last, EditHistory.isWordByte(last) { return nil }
					shift += change.new.count - change.range.count
				} else if change.range.lowerBound < edit.range.upperBound {
					return nil
				} else if change.range.lowerBound == edit.range.upperBound, let first = change.new.first, EditHistory.isWordByte(first) {
					return nil
				}
			}
			let range = edit.range.lowerBound + shift..<edit.range.upperBound + shift
			guard range.upperBound <= current.byteCount, current.bytes(in: range) == after.bytes(in: edit.range) else { return nil }
			result.append((range, edit.text))
		}
		return result
	}

	/// What differs, word by word within the lines that do.
	private static func changes(from old: Rope, to new: Rope) -> [(range: Range<Int>, new: ArraySlice<UInt8>)] {
		var result: [(range: Range<Int>, new: ArraySlice<UInt8>)] = []
		for (range, text) in PHPFormatter.edits(from: old.string, to: new.string) {
			let before = words(old.bytes(in: range)), after = words(Array(text.utf8))
			guard before.count + after.count <= maxWords else {
				result.append((range, Array(text.utf8)[...]))
				continue
			}
			var at = range.lowerBound
			for run in LineDiff.diff(before, after) {
				let length = before[run.old].reduce(0) { $0 + $1.count }
				if run.kind != .equal {
					let written = Array(after[run.new].joined())
					// A word taken out and another put in its place is one change.
					if let last = result.last, last.range.upperBound == at {
						result[result.count - 1] = (last.range.lowerBound..<at + length, last.new + written)
					} else {
						result.append((at..<at + length, written[...]))
					}
				}
				at += length
			}
		}
		return result
	}

	private static let maxWords = 20_000

	/// Words and the single characters between them.
	private static func words(_ bytes: [UInt8]) -> [ArraySlice<UInt8>] {
		var result: [ArraySlice<UInt8>] = [], start = 0
		for at in bytes.indices where at > start && !(EditHistory.isWordByte(bytes[at]) && EditHistory.isWordByte(bytes[at - 1])) {
			result.append(bytes[start..<at])
			start = at
		}
		if start < bytes.count { result.append(bytes[start...]) }
		return result
	}

	public static func same(_ one: Rope, _ other: Rope) -> Bool {
		one.byteCount == other.byteCount && one.bytes(in: 0..<one.byteCount) == other.bytes(in: 0..<other.byteCount)
	}
}
