import Foundation

/// How far a Git command is, read from what it writes with `--progress`. Git counts every step from zero
/// again, here the steps make one number that only grows.
nonisolated public final class GitProgress: @unchecked Sendable {
	public struct Step: Equatable, Sendable {
		/// The line of Git, in the language it speaks.
		public let text: String
		/// 0 to 100 of the whole command.
		public let percent: Double
	}

	/// A transfer has steps before and after the data itself, the other commands only one.
	private let isTransfer: Bool
	private let report: @Sendable (Step) -> Void
	private let lock = NSLock()
	private var rest = ""
	private var title = ""
	private var steps = 0
	private var hasData = false
	private var highest = 0.0

	public init(isTransfer: Bool, report: @escaping @Sendable (Step) -> Void) {
		self.isTransfer = isTransfer
		self.report = report
	}

	/// Takes the error output as it comes, a line may be cut anywhere.
	public func read(_ data: Data) {
		lock.lock()
		defer { lock.unlock() }
		rest += String(decoding: data, as: UTF8.self)
		var lines = rest.split(omittingEmptySubsequences: false) { $0 == "\r" || $0 == "\n" || $0 == "\r\n" }.map(String.init)
		// Only the end of a line tells that its numbers are whole.
		rest = lines.popLast() ?? ""
		if let step = lines.compactMap({ step($0) }).last { report(step) }
	}

	private func step(_ line: String) -> Step? {
		let line = line.trimmingCharacters(in: .whitespaces)
		guard let counts = Self.counts(in: line) else { return nil }
		// The words are translated, so the steps are told apart by their order and the data by its size.
		let title = String(line[..<counts.start])
		if title != self.title {
			self.title = title
			steps += 1
		}
		let part: (from: Double, to: Double)
		if !isTransfer {
			part = (0, 100)
		} else if line[counts.end...].hasPrefix(", ") && line.contains("iB") || !hasData && steps == 3 {
			hasData = true
			part = (15, 85)
		} else if hasData {
			part = highest < 85 && title == dataTitle ? (15, 85) : (85, 99)
		} else {
			part = steps == 1 ? (0, 5) : (5, 15)
		}
		if part.from == 15 { dataTitle = title }
		highest = max(highest, part.from + (part.to - part.from) * counts.fraction)
		// The percentage of the step alone would confuse next to the one of the whole.
		let text = line.replacing(/[0-9]{1,3}% \(/, with: "(").split(separator: " ").joined(separator: " ")
		return Step(text: text, percent: highest)
	}

	private var dataTitle = ""

	/// "Receiving objects:  42% (420/1000)" and "Rebasing (3/10)".
	private static func counts(in line: String) -> (start: String.Index, end: String.Index, fraction: Double)? {
		guard let match = line.firstMatch(of: /(?:[0-9]{1,3}% )?\(([0-9]+)\/([0-9]+)\)/), let done = Double(match.1),
		      let all = Double(match.2), all > 0 else { return nil }
		return (match.range.lowerBound, match.range.upperBound, min(1, done / all))
	}

	/// What stays of the error output when the progress is left out.
	static func withoutProgress(_ text: String) -> String {
		text.split(separator: "\n", omittingEmptySubsequences: false).compactMap { line -> Substring? in
			let parts = line.split(separator: "\r")
			guard let last = parts.last else { return line }
			return counts(in: String(last)) == nil ? last : nil
		}.joined(separator: "\n")
	}
}
