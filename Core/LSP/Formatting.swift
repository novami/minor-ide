import Foundation

nonisolated extension LanguageServer {
	public var supportsFormatting: Bool {
		guard isRunning else { return false }
		switch capabilities["documentFormattingProvider"] {
		case .bool(true), .object: return true
		default: return false
		}
	}

	private var supportsRangeFormatting: Bool {
		switch capabilities["documentRangeFormattingProvider"] {
		case .bool(true), .object: return true
		default: return false
		}
	}

	/// Byte replacements that format the document, or only the lines of `range` when given.
	/// A server without range formatting formats the whole file and the edits outside those
	/// lines are dropped. Nil when the server sends overlapping edits.
	public func format(uri: String, range: Range<Int>? = nil, in rope: Rope, settings: FormatSettings) async throws -> [(Range<Int>, String)]? {
		let options = settings.options
		let lines = range.map { rope.lineSpan(of: $0) }
		let result: JSONValue
		// The one that formats these files knows only whole ones.
		if let lines, supportsRangeFormatting, companion?.serves(uri) != true {
			result = try await request("textDocument/rangeFormatting", [
				"textDocument": ["uri": .string(uri)],
				"range": rope.lspRange(lines, encoding: positionEncoding).json,
				"options": options,
			])
		} else {
			result = try await request("textDocument/formatting", ["textDocument": ["uri": .string(uri)], "options": options])
		}
		let edits = (result.arrayValue ?? []).compactMap { TextEdit($0) }
		guard var list = rope.replacements(edits, encoding: positionEncoding) else { return nil }
		// The whole file in one piece would move the caret and open what is folded.
		if list.count == 1, list[0].0.lowerBound == 0, list[0].0.upperBound >= rope.byteCount - 1 {
			list = PHPFormatter.edits(from: rope.string(in: list[0].0), to: list[0].1)
		}
		guard let lines else { return list }
		return list.filter { lines.lowerBound <= $0.0.lowerBound && $0.0.upperBound <= lines.upperBound }
	}
}

nonisolated extension Rope {
	/// The whole lines `range` touches, including the last line's line break.
	func lineSpan(of range: Range<Int>) -> Range<Int> {
		let first = line(containing: range.lowerBound)
		// A selection ending at the start of a line does not take that line.
		let endLine = range.isEmpty ? first : line(containing: max(range.lowerBound, range.upperBound - 1))
		return offset(ofLine: first)..<(endLine + 1 < lineCount ? offset(ofLine: endLine + 1) : byteCount)
	}
}

nonisolated extension FormatSettings {
	/// `FormattingOptions` of the protocol, where `tabSize` is also the number of spaces of a level.
	var options: JSONValue {
		let isSpaces = indentStyle == .space
		return ["tabSize": .number(Double(isSpaces ? indentSize : tabWidth)), "insertSpaces": .bool(isSpaces)]
	}
}
