/// Puts together two changed versions of a text that started from the same base.
nonisolated public enum ThreeWayMerge {
	public struct Result: Sendable, Equatable {
		public var text: String
		/// Lines of `text` where both sides changed the same place. They are as in `mine`.
		public var conflicts: [Range<Int>]
	}

	public static func merge(base: String, mine: String, theirs: String) -> Result {
		if base == theirs || mine == theirs { return Result(text: mine, conflicts: []) }
		if base == mine { return Result(text: theirs, conflicts: []) }
		let old = base.components(separatedBy: "\n")
		let a = mine.components(separatedBy: "\n"), b = theirs.components(separatedBy: "\n")
		let changesA = SideBySide.layout(old, a).blocks, changesB = SideBySide.layout(old, b).blocks
		var lines: [String] = [], conflicts: [Range<Int>] = []
		var i = 0, j = 0, position = 0
		while i < changesA.count || j < changesB.count {
			let firstA = i, firstB = j
			let start = min(i < changesA.count ? changesA[i].old.lowerBound : .max, j < changesB.count ? changesB[j].old.lowerBound : .max)
			var end = start
			// Changes that overlap or touch belong together.
			while true {
				if i < changesA.count, changesA[i].old.lowerBound <= end {
					end = max(end, changesA[i].old.upperBound)
					i += 1
				} else if j < changesB.count, changesB[j].old.lowerBound <= end {
					end = max(end, changesB[j].old.upperBound)
					j += 1
				} else {
					break
				}
			}
			lines += old[position..<start]
			position = end
			let sideA = side(a, changesA[firstA..<i], start..<end), sideB = side(b, changesB[firstB..<j], start..<end)
			if firstA == i {
				lines += sideB
			} else {
				if firstB != j, sideA != sideB { conflicts.append(lines.count..<lines.count + sideA.count) }
				lines += sideA
			}
		}
		lines += old[position...]
		return Result(text: lines.joined(separator: "\n"), conflicts: conflicts)
	}

	/// The lines a side has in place of `range` of the base.
	private static func side(_ lines: [String], _ changes: ArraySlice<SideBySide.Block>, _ range: Range<Int>) -> ArraySlice<String> {
		guard let first = changes.first, let last = changes.last else { return [] }
		return lines[first.new.lowerBound - (first.old.lowerBound - range.lowerBound)..<last.new.upperBound + (range.upperBound - last.old.upperBound)]
	}
}
