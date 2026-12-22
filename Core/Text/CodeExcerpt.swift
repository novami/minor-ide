import Foundation

/// A line of a file with its neighbours, to show in a list where something was found.
nonisolated public struct CodeExcerpt: Equatable, Sendable {
	public struct Line: Equatable, Sendable {
		/// From 0, as in the file.
		public let number: Int
		public let text: String
	}

	/// Up to three lines. The first and the last line of a file have two on their other side.
	public let lines: [Line]
	/// The number of the line it is about.
	public let line: Int

	/// The indentation the lines share is left out. A long line is cut so that `highlight` stays in it.
	public init(_ text: String, line: Int, highlight: String) {
		let all = text.utf8.split(separator: 0x0A, omittingEmptySubsequences: false) // "\r\n" is one Character
		let line = min(max(0, line), all.count - 1)
		let first = max(0, min(line - 1, all.count - 3))
		let shown = all[first..<min(all.count, first + 3)].map { line in
			String(decoding: line.prefix(4000), as: UTF8.self).replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\t", with: "    ")
		}
		let indent = shown.filter { $0.contains { $0 != " " } }.map { $0.prefix { $0 == " " }.count }.min() ?? 0
		self.line = line
		lines = shown.enumerated().map { index, text in
			let body = String(text.dropFirst(indent))
			return Line(number: first + index, text: first + index == line ? Self.cut(body, around: highlight) : String(body.prefix(200)))
		}
	}

	private static func cut(_ text: String, around highlight: String) -> String {
		guard !highlight.isEmpty, let found = text.range(of: highlight, options: .caseInsensitive),
		      text.distance(from: text.startIndex, to: found.upperBound) > 70 else { return String(text.prefix(200)) }
		let start = text.index(found.lowerBound, offsetBy: -20, limitedBy: text.startIndex) ?? text.startIndex
		return "…" + text[start...].prefix(200)
	}

	/// The line with the byte `offset` of the UTF-8 text.
	public static func line(at offset: Int, in text: String) -> Int {
		text.utf8.prefix(offset).reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
	}
}
