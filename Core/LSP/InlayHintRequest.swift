import Foundation


nonisolated extension LanguageServer {
	/// Names of parameters and types the server shows in the text of the document.
	public func inlayHints(uri: String, in rope: Rope) async throws -> [InlayHint] {
		let end = rope.position(ofByte: rope.byteCount, encoding: positionEncoding)
		let result = try await request("textDocument/inlayHint", [
			"textDocument": ["uri": .string(uri)],
			"range": ["start": ["line": 0, "character": 0], "end": ["line": .number(Double(end.line)), "character": .number(Double(end.character))]],
		])
		return Self.decodeInlayHints(result, in: rope, encoding: positionEncoding)
	}

	static func decodeInlayHints(_ json: JSONValue, in rope: Rope, encoding: PositionEncoding) -> [InlayHint] {
		(json.arrayValue ?? []).prefix(5000).compactMap { item in
			guard let line = item["position"]?["line"]?.doubleValue.flatMap({ Int(exactly: $0) }), line >= 0, line < rope.lineCount,
			      let character = item["position"]?["character"]?.doubleValue.flatMap({ Int(exactly: $0) }), character >= 0 else { return nil }
			let label = item["label"]?.stringValue ?? (item["label"]?.arrayValue ?? []).compactMap { $0["value"]?.stringValue }.joined()
			guard !label.isEmpty, !label.contains("\n") else { return nil }
			return InlayHint(offset: rope.byteOffset(of: Position(line: line, character: character), encoding: encoding),
			                 label: InlayHint.shortened(label.trimmingCharacters(in: .whitespaces)))
		}
	}
}
