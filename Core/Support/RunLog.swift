import Foundation

/// The log of a job of GitHub Actions, made readable: without times, colors and what the runner does around the steps, with errors told
/// from warnings and places in files of the project.
nonisolated public struct RunLog: Equatable, Sendable {
	public enum Kind: Equatable, Sendable { case plain, command, heading, warning, error }

	public struct Place: Equatable, Sendable {
		/// In the text of the line.
		public let range: NSRange
		/// Of the repository.
		public let path: String
		public let line: Int?
	}

	public struct Line: Equatable, Sendable {
		public let text: String
		public let kind: Kind
		public let places: [Place]
	}

	/// A step that failed says so by its exit code, the reason is above.
	static let exitCode = "Process completed with exit code"
	private static let longest = 2000

	public let lines: [Line]
	/// How many lines at the start were left out.
	public let omitted: Int
	/// The lines that tell what failed, each text once.
	public let errors: [Line]

	/// The output of `gh run view --log-failed`: job, step and line with its time, parted by tabs. Errors come from all of it,
	/// `limit` is how many of the last lines are kept.
	public init(_ data: Data, files: RunFiles, limit: Int = 5000) {
		var all: [(text: String, kind: Kind)] = []
		for raw in data.split(separator: 10, omittingEmptySubsequences: false) {
			let parts = raw.split(separator: 9, maxSplits: 2, omittingEmptySubsequences: false)
			let line = Self.clean(Self.withoutTime(parts.count == 3 ? parts[2] : raw))
			if let line { all.append(line) }
		}
		while all.last?.text.isEmpty == true { all.removeLast() }
		// What follows only tidies up, unless it is what failed.
		if let end = all.firstIndex(where: { $0.text == "Post job cleanup." }), !all[end...].contains(where: { $0.kind == .error }) {
			all.removeSubrange(end...)
		}
		func line(_ found: (text: String, kind: Kind)) -> Line { Line(text: found.text, kind: found.kind, places: files.places(in: found.text)) }
		omitted = max(0, all.count - limit)
		lines = all.suffix(limit).map(line)
		var seen: Set<String> = []
		let failed = all.filter { $0.kind == .error && seen.insert($0.text.trimmingCharacters(in: .whitespaces)).inserted }
		let reasons = failed.filter { !$0.text.hasPrefix(Self.exitCode) }
		errors = (reasons.isEmpty ? failed : reasons).map(line)
	}

	/// `2026-01-01T10:00:00.1234567Z ` starts each line, a byte order mark the first one.
	private static func withoutTime(_ line: Data.SubSequence) -> Data.SubSequence {
		let line = line.starts(with: [0xEF, 0xBB, 0xBF]) ? line.dropFirst(3) : line
		let head = line.prefix(32)
		guard head.count > 20, head.dropFirst(4).first == 45, head.dropFirst(10).first == 84, let end = head.firstIndex(of: 32), end > head.startIndex, head[end - 1] == 90
		else { return line }
		return line[(end + 1)...]
	}

	/// Nil for a line that only ends a group.
	private static func clean(_ line: Data.SubSequence) -> (text: String, kind: Kind)? {
		let raw = withEscapes(line)
		// The runner writes the commands of a step in this color.
		let isCommand = raw.starts(with: Array("\u{1B}[36;1m".utf8))
		var text = withoutControl(raw)
		if text.utf8.count > longest { text = String(text.prefix(longest)) + "…" }
		if isCommand { return (text, .command) }
		for (mark, kind) in [("##[group]", Kind.heading), ("##[error]", .error), ("##[warning]", .warning), ("##[notice]", .plain), ("##[debug]", .plain),
		                     ("##[command]", .command), ("[command]", .command)] where text.hasPrefix(mark) {
			return (String(text.dropFirst(mark.count)), kind)
		}
		return text.hasPrefix("##[endgroup]") ? nil : (text, kind(of: text))
	}

	/// `gh` writes the control characters of a log as `^[` and `^G`.
	private static func withEscapes(_ line: Data.SubSequence) -> Data.SubSequence {
		guard line.contains(94) else { return line }
		var out = Data(), at = line.startIndex, isInLink = false
		while at < line.endIndex {
			let next = at + 1 < line.endIndex ? line[at + 1] : 0, after = at + 2 < line.endIndex ? line[at + 2] : 0
			if line[at] == 94, next == 0x5B, after == 0x5B || after == 0x5D || isInLink {
				out.append(27)
				isInLink = after == 0x5D
				at += 2
			} else if line[at] == 94, next == 0x47, isInLink {
				out.append(7)
				isInLink = false
				at += 2
			} else {
				out.append(line[at])
				at += 1
			}
		}
		return out[...]
	}

	/// Without escape sequences, and of a line that is written over again only its last state.
	private static func withoutControl(_ raw: Data.SubSequence) -> String {
		var out: [UInt8] = []
		var at = raw.startIndex
		while at < raw.endIndex {
			let byte = raw[at]
			at += 1
			if byte == 13 {
				if at < raw.endIndex { out.removeAll(keepingCapacity: true) }
			} else if byte == 27, at < raw.endIndex {
				let kind = raw[at]
				at += 1
				if kind == 0x5B { // [ … a letter
					while at < raw.endIndex, !(0x40...0x7E).contains(raw[at]) { at += 1 }
					at = min(at + 1, raw.endIndex)
				} else if kind == 0x5D { // ] … BEL or ESC \
					while at < raw.endIndex, raw[at] != 7, raw[at] != 27 { at += 1 }
					at = min(at + (at < raw.endIndex && raw[at] == 27 ? 2 : 1), raw.endIndex)
				}
			} else if byte >= 32 || byte == 9 {
				out.append(byte)
			}
		}
		return String(decoding: out, as: UTF8.self)
	}

	// swiftlint:disable:next force_try
	private static let failure = try! NSRegularExpression(pattern: [
		#"(?:^|[\s:(\[])(?:(?i:fatal |parse |syntax |compile )?(?:[Ee]rror|ERROR|FATAL)|panic|fatal)(?: ?\[[\w.-]+\]| [A-Z]{1,6}\d+)?:(?:\s|$)"#,
		#"(?:^|[\s\\(])[A-Z]\w*(?:Error|Exception)(?: ?\[\w+\])?:(?:\s|$)"#,
		#"^\s*(?:Test [Cc]ase '.*' failed\b|--- FAIL: |-- Failed: |FAIL\s|[✖✗×✘] |npm (?:ERR!|error) |not ok \d|Failed asserting |FAILURES!)"#,
		#"\[ERROR\]"#,
	].joined(separator: "|"))
	// swiftlint:disable:next force_try
	private static let warning = try! NSRegularExpression(pattern: #"(?:^|[\s:(\[])(?i:warning|deprecated|deprecation)(?: ?\[[\w.-]+\]| [A-Z]{1,6}\d+)?:(?:\s|$)|\[WARNING\]|^npm warn "#)

	static func kind(of text: String) -> Kind {
		let whole = NSRange(location: 0, length: text.utf16.count)
		let failed = failure.firstMatch(in: text, range: whole)?.range.location, warned = warning.firstMatch(in: text, range: whole)?.range.location
		// `warning: … error: …` is a warning.
		guard let failed else { return warned == nil ? .plain : .warning }
		return warned.map { $0 < failed } == true ? .warning : .error
	}
}

/// The files of the repository, to find those that a log of another machine names.
nonisolated public struct RunFiles: Sendable {
	private let named: [String: [String]]

	public init(_ files: [String]) { named = Dictionary(grouping: files) { String($0.suffix(from: $0.lastIndex(of: "/").map($0.index(after:)) ?? $0.startIndex)) } }

	/// `a/b.php:3`, `b.ts(3,5)`, `b.php on line 3` or just a file.
	// swiftlint:disable:next force_try
	private static let pattern = try! NSRegularExpression(
		pattern: #"(?<![\w/\\.@-])((?:[A-Za-z]:)?[\w@.+~\-/\\$\[\]]*[\w\])$]\.[A-Za-z][A-Za-z0-9]{0,8})(?!\w)(?:\((\d+)(?:,\s?\d+)?\)|:(\d+)|(?: on line |:line | \(line )(\d+))?"#)

	func places(in text: String) -> [RunLog.Place] {
		guard text.contains(".") else { return [] }
		let ns = text as NSString
		return Self.pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
			guard let path = path(of: ns.substring(with: match.range(at: 1))) else { return nil }
			let line = (2...4).lazy.map { match.range(at: $0) }.first { $0.location != NSNotFound }.flatMap { Int(ns.substring(with: $0)) }
			return RunLog.Place(range: match.range, path: path, line: line.flatMap { $0 > 0 ? $0 : nil })
		}
	}

	/// The file of the repository that a path from another machine means, nil when none or more fit.
	func path(of written: String) -> String? {
		var path = written.replacing("\\", with: "/")
		// A runner checks out to `…/work/name/name`.
		var isWhole = false
		if let match = path.firstMatch(of: #/^.*?\/(?:_?work|__w)\/([^\/]+)\/\1\//#) ?? path.firstMatch(of: #/^\/github\/workspace\/()/#) {
			path = String(path[match.range.upperBound...])
			isWhole = true
		}
		let isAbsolute = path.hasPrefix("/") || path.contains(":")
		var parts = path.split(separator: "/").filter { $0 != "." }
		// Out of the repository or a package, which is not in it.
		guard let name = parts.last, !parts.contains(".."), let files = named[String(name)] else { return nil }
		while !parts.isEmpty {
			let tail = parts.joined(separator: "/")
			if files.contains(tail) { return tail }
			if isWhole { return nil }
			// A step may run in a folder of the repository, a container has it elsewhere. A bare name says too little of a foreign path.
			if !isAbsolute || parts.count > 1 {
				let found = files.filter { $0.hasSuffix("/" + tail) }
				if found.count == 1 { return found[0] }
			}
			guard isAbsolute, parts.count > 2 else { return nil }
			parts.removeFirst()
		}
		return nil
	}
}
