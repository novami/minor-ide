/// The conflicts Git leaves in a file (`<<<<<<<`, `=======`, `>>>>>>>`, and `|||||||` with the
/// diff3 style), and the text that results from choosing a side of each.
nonisolated public enum MergeConflicts {
	public struct Conflict: Sendable, Equatable {
		public var ours: [String] = []
		public var theirs: [String] = []
		public var base: [String]?
		public var oursMarker = ""
		public var baseMarker: String?
		public var theirsMarker = ""
	}

	public enum Segment: Sendable, Equatable {
		case text([String])
		case conflict(Conflict)
	}

	public enum Choice: Sendable, Equatable {
		case unresolved, ours, theirs, oursThenTheirs, theirsThenOurs
	}

	/// A marker is seven of its character, alone or followed by a space and a label.
	static func isMarker(_ line: String, _ mark: Character) -> Bool {
		let text = line.hasSuffix("\r") ? String(line.dropLast()) : line
		guard text.prefix(while: { $0 == mark }).count == 7 else { return false }
		return text.count == 7 || text.dropFirst(7).first == " "
	}

	/// The segments of a file, nil when the markers do not pair up.
	public static func parse(_ lines: [String]) -> [Segment]? {
		enum State { case text, ours, base, theirs }
		var state = State.text
		var segments: [Segment] = []
		var text: [String] = []
		var conflict = Conflict()
		func flush() {
			if !text.isEmpty { segments.append(.text(text)) }
			text = []
		}
		for line in lines {
			switch state {
			case .text:
				if isMarker(line, "<") {
					flush()
					conflict = Conflict(oursMarker: line)
					state = .ours
				} else {
					text.append(line)
				}
			case .ours:
				if isMarker(line, "|") {
					conflict.baseMarker = line
					conflict.base = []
					state = .base
				} else if isMarker(line, "=") {
					state = .theirs
				} else if isMarker(line, "<") || isMarker(line, ">") {
					return nil
				} else {
					conflict.ours.append(line)
				}
			case .base:
				if isMarker(line, "=") {
					state = .theirs
				} else if isMarker(line, "<") || isMarker(line, ">") {
					return nil
				} else {
					conflict.base?.append(line)
				}
			case .theirs:
				if isMarker(line, ">") {
					conflict.theirsMarker = line
					segments.append(.conflict(conflict))
					state = .text
				} else if isMarker(line, "<") {
					return nil
				} else {
					conflict.theirs.append(line)
				}
			}
		}
		guard state == .text else { return nil }
		flush()
		return segments
	}

	public static func lines(of conflict: Conflict, _ choice: Choice) -> [String] {
		switch choice {
		case .ours: conflict.ours
		case .theirs: conflict.theirs
		case .oursThenTheirs: conflict.ours + conflict.theirs
		case .theirsThenOurs: conflict.theirs + conflict.ours
		case .unresolved:
			[conflict.oursMarker] + conflict.ours + (conflict.base.map { [conflict.baseMarker ?? ""] + $0 } ?? [])
				+ ["======="] + conflict.theirs + [conflict.theirsMarker]
		}
	}

	/// The whole text, the conflicts in the order of `choices`.
	public static func result(_ segments: [Segment], _ choices: [Choice]) -> [String] {
		var out: [String] = []
		var index = 0
		for segment in segments {
			switch segment {
			case .text(let lines): out += lines
			case .conflict(let conflict):
				out += lines(of: conflict, index < choices.count ? choices[index] : .unresolved)
				index += 1
			}
		}
		return out
	}
}
