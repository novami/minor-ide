import Foundation

/// Changes to files from rename, a code action or `workspace/applyEdit`.
nonisolated public struct WorkspaceEdit: Sendable {
	public struct FileEdit: Sendable {
		public var uri: String
		/// The document version the edits were computed for (nil: any).
		public var version: Int?
		public var edits: [TextEdit]
		/// What every edit replaces, ignoring case (nil: not checked).
		public var expected: String?
		/// Alternatively, each text the edits replace may be any of these (lowercase).
		public var expectedTexts: Set<String>?

		public var url: URL? {
			guard let url = URL(string: uri), url.isFileURL else { return nil }
			return url.standardizedFileURL
		}
	}

	public var files: [FileEdit]
	/// It creates, renames or deletes files, which the client does not do.
	public var hasFileOperations: Bool
	/// Files to rename once the edits are made.
	public var moves: [Move] = []
	/// What the user should know before applying it.
	public var remarks: [String] = []
	/// Places that may belong to the change. The user says which do.
	public var possible: [Possible] = []

	public struct Possible: Sendable {
		public let url: URL
		public let edit: TextEdit
		/// The text there now.
		public let expected: String
		/// Why it is not certain.
		public let note: String
		/// Whether there is something to replace at all.
		public let isChangeable: Bool

		/// Stays the same for another new name.
		public var key: Key { Key(url: url, start: edit.range.start) }

		public struct Key: Hashable, Sendable {
			let url: URL
			let start: Position
		}
	}

	/// Where the places that were not chosen are once this edit is made. A name never spans lines, so only what changes before it on its line moves it.
	public func left(_ places: [Possible]) -> [Location] {
		places.map { place in
			let url = place.url.standardizedFileURL, start = place.edit.range.start
			var shift = 0
			for other in files.first(where: { $0.url == url })?.edits ?? [] where other.range.start.line == start.line && other.range.end.character <= start.character && other.range != place.edit.range {
				shift += other.newText.utf16.count - (other.range.end.character - other.range.start.character)
			}
			var range = place.edit.range
			range.start.character += shift
			if range.end.line == start.line { range.end.character += shift }
			return Location(uri: (moved(url) ?? place.url).absoluteString, range: range)
		}
	}

	/// Where the file is after the moves, also one in a moved folder. Nil when it stays. A file with a move of its own goes by that.
	public func moved(_ url: URL) -> URL? {
		let path = url.stablePath
		if let own = moves.first(where: { $0.from.stablePath == path }) { return own.to }
		return moves.lazy.compactMap { move in
			let old = move.from.stablePath
			return path.hasPrefix(old + "/") ? URL(fileURLWithPath: move.to.path + path.dropFirst(old.count)) : nil
		}.first
	}

	/// Whether a folder that the file is in moves.
	func isCarried(_ url: URL) -> Bool { moves.contains { url.stablePath.hasPrefix($0.from.stablePath + "/") } }

	/// The edit with the places the user chose.
	public func including(_ chosen: [Possible]) -> WorkspaceEdit {
		var result = self
		for place in chosen where place.isChangeable {
			let text = place.expected.lowercased()
			if let at = result.files.firstIndex(where: { $0.url == place.url.standardizedFileURL }) {
				result.files[at].edits.append(place.edit)
				result.files[at].expectedTexts = (result.files[at].expectedTexts ?? Set([result.files[at].expected?.lowercased()].compactMap(\.self))).union([text])
			} else {
				result.files.append(FileEdit(uri: place.url.absoluteString, version: nil, edits: [place.edit], expected: nil, expectedTexts: [text]))
			}
		}
		return result
	}

	/// Both places are those before and after the whole change, also for a file in a folder that moves too.
	public struct Move: Sendable {
		public var from: URL
		public var to: URL

		public init(from: URL, to: URL) {
			self.from = from
			self.to = to
		}
	}

	public init(files: [FileEdit], moves: [Move] = [], remarks: [String] = []) {
		self.files = files
		hasFileOperations = false
		self.moves = moves
		self.remarks = remarks
	}

	public init?(_ json: JSONValue?) {
		guard let json, case .object = json else { return nil }
		var files: [FileEdit] = []
		var operations = false
		if let changes = json["documentChanges"]?.arrayValue {
			for change in changes {
				guard let doc = change["textDocument"], let uri = doc["uri"]?.stringValue else {
					operations = true
					continue
				}
				let edits = (change["edits"]?.arrayValue ?? []).compactMap { TextEdit($0) }
				files.append(FileEdit(uri: uri, version: doc["version"]?.doubleValue.map { Int($0) }, edits: edits))
			}
		} else if case .object(let changes)? = json["changes"] {
			for (uri, edits) in changes.sorted(by: { $0.key < $1.key }) {
				files.append(FileEdit(uri: uri, version: nil, edits: (edits.arrayValue ?? []).compactMap { TextEdit($0) }))
			}
		}
		// Edits of one file may come in several entries.
		var merged: [FileEdit] = []
		for f in files where !f.edits.isEmpty {
			if let i = merged.firstIndex(where: { $0.uri == f.uri }) { merged[i].edits += f.edits } else { merged.append(f) }
		}
		self.files = merged
		hasFileOperations = operations
	}

	public var isEmpty: Bool { files.isEmpty && moves.isEmpty }
	public var editCount: Int { files.reduce(0) { $0 + $1.edits.count } }
}

nonisolated extension Rope {
	/// Byte replacements of LSP text edits, in order, nil when edits overlap.
	public func replacements(_ edits: [TextEdit], encoding: PositionEncoding) -> [(Range<Int>, String)]? {
		// Insertions go before a replacement starting at the same place. Insertions at one
		// place keep the server's order (the spec asks for that).
		let list = edits.enumerated().map { (i, e) in (range(of: e.range, encoding: encoding), e.newText, i) }
			.sorted { ($0.0.lowerBound, $0.0.upperBound, $0.2) < ($1.0.lowerBound, $1.0.upperBound, $1.2) }
		for (a, b) in zip(list, list.dropFirst()) where b.0.lowerBound < a.0.upperBound { return nil }
		return list.map { ($0.0, $0.1) }
	}
}

/// One entry of `textDocument/codeAction`: a fix or refactoring with an edit, a command or both.
nonisolated public struct CodeAction: Sendable {
	public var title: String
	/// "quickfix", "refactor.extract", "source.organizeImports"… (empty when not given).
	public var kind: String
	public var isPreferred: Bool
	/// Why it cannot be applied now (shown greyed out).
	public var disabledReason: String?
	public var edit: WorkspaceEdit?
	/// `Command`: run after the edit (`workspace/executeCommand`).
	public var command: JSONValue?
	/// The action as sent. `codeAction/resolve` takes it back.
	public var json: JSONValue

	public init?(_ json: JSONValue) {
		guard let title = json["title"]?.stringValue else { return nil }
		self.title = title
		self.json = json
		if let name = json["command"]?.stringValue {
			// A bare Command.
			kind = ""
			isPreferred = false
			disabledReason = nil
			edit = nil
			command = ["title": .string(title), "command": .string(name), "arguments": json["arguments"] ?? []]
			return
		}
		kind = json["kind"]?.stringValue ?? ""
		isPreferred = json["isPreferred"] == .bool(true)
		disabledReason = json["disabled"]?["reason"]?.stringValue
		edit = WorkspaceEdit(json["edit"])
		command = json["command"]
	}

	public var isQuickFix: Bool { kind == "quickfix" || kind.hasPrefix("quickfix.") }
}

nonisolated extension LanguageServer {
	private func provides(_ capability: String) -> Bool {
		guard isRunning else { return false }
		switch capabilities[capability] {
		case .bool(true), .object: return true
		default: return false
		}
	}

	public var supportsCodeActions: Bool { provides("codeActionProvider") }
	public var supportsRename: Bool { provides("renameProvider") }

	/// Code actions for `range` of an open document. `diagnostics` are the LSP diagnostics
	/// there (with ranges in the current text). Disabled ones come last.
	public func codeActions(uri: String, range: Range<Int>, in rope: Rope, diagnostics: [JSONValue]) async throws -> [CodeAction] {
		let params: JSONValue = [
			"textDocument": ["uri": .string(uri)],
			"range": rope.lspRange(range, encoding: positionEncoding).json,
			"context": ["diagnostics": .array(diagnostics), "triggerKind": 1],
		]
		let actions = (try await request("textDocument/codeAction", params).arrayValue ?? []).compactMap(CodeAction.init)
		return actions.filter { $0.disabledReason == nil } + actions.filter { $0.disabledReason != nil }
	}

	/// Fills in the edit of an action sent without one (`codeAction/resolve`), when the server can.
	public func resolve(_ action: CodeAction) async throws -> CodeAction {
		guard action.edit == nil, action.command == nil || action.json["data"] != nil,
		      capabilities["codeActionProvider"]?["resolveProvider"] == .bool(true),
		      let resolved = CodeAction(try await request("codeAction/resolve", action.json)) else { return action }
		return resolved
	}

	/// Runs a command (`workspace/executeCommand`). Its edits come back as `workspace/applyEdit`.
	public func execute(_ command: JSONValue) async throws {
		guard let name = command["command"]?.stringValue else { return }
		_ = try await request("workspace/executeCommand", ["command": .string(name), "arguments": command["arguments"] ?? []])
	}

	/// The symbol at `offset` that can be renamed and its current name, nil when there is none.
	/// Without `prepareRename` the word at `offset`.
	public func prepareRename(uri: String, offset: Int, in rope: Rope) async throws -> (range: Range<Int>, name: String)? {
		let word = rope.wordRange(at: offset)
		guard capabilities["renameProvider"]?["prepareProvider"] == .bool(true) else {
			return word.isEmpty ? nil : (word, rope.string(in: word))
		}
		let result = try await request("textDocument/prepareRename", [
			"textDocument": ["uri": .string(uri)],
			"position": rope.position(ofByte: offset, encoding: positionEncoding).json,
		])
		if let range = LSPRange(result) {
			let r = rope.range(of: range, encoding: positionEncoding)
			return (r, rope.string(in: r))
		}
		if let range = LSPRange(result["range"]) {
			let r = rope.range(of: range, encoding: positionEncoding)
			return (r, result["placeholder"]?.stringValue ?? rope.string(in: r))
		}
		if result["defaultBehavior"] == .bool(true), !word.isEmpty { return (word, rope.string(in: word)) }
		return nil
	}

	/// The edits renaming the symbol at `offset` to `newName`.
	public func rename(uri: String, offset: Int, in rope: Rope, to newName: String) async throws -> WorkspaceEdit? {
		WorkspaceEdit(try await request("textDocument/rename", [
			"textDocument": ["uri": .string(uri)],
			"position": rope.position(ofByte: offset, encoding: positionEncoding).json,
			"newName": .string(newName),
		]))
	}
}

nonisolated extension Rope {
	/// The changed lines as they will read after `replacements` (sorted, not overlapping),
	/// each with the new text marked (byte ranges in `text`). Long lines are cut around it.
	public func previewLines(_ replacements: [(Range<Int>, String)]) -> [FileSearchLine] {
		var lines: [FileSearchLine] = []
		var i = 0
		while i < replacements.count {
			let line = line(containing: replacements[i].0.lowerBound)
			var full = lineRange(line)
			while full.upperBound > full.lowerBound, [0x0A, 0x0D].contains(byte(at: full.upperBound - 1)) {
				full = full.lowerBound..<(full.upperBound - 1)
			}
			var text = [UInt8](), marked: [Range<Int>] = []
			var at = full.lowerBound
			while i < replacements.count, replacements[i].0.lowerBound <= full.upperBound,
			      self.line(containing: replacements[i].0.lowerBound) == line {
				let (range, new) = replacements[i]
				text += Array(string(in: at..<range.lowerBound).utf8)
				let start = text.count
				// A multi-line replacement shows its first line.
				text += Array((new.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? "").utf8)
				marked.append(start..<text.count)
				at = min(max(range.upperBound, at), full.upperBound)
				i += 1
			}
			text += Array(string(in: at..<max(at, full.upperBound)).utf8)
			// Cut around the marks: 60 bytes before the first, 160 after the last.
			var from = max(0, (marked.first?.lowerBound ?? 0) - 60)
			var to = min(text.count, (marked.last?.upperBound ?? 0) + 160)
			while from > 0, text[from] & 0xC0 == 0x80 { from -= 1 }
			while to < text.count, text[to] & 0xC0 == 0x80 { to += 1 }
			let cut = String(decoding: text[from..<to], as: UTF8.self)
			lines.append(FileSearchLine(line: line, column: from, text: cut,
			                            ranges: marked.map { ($0.lowerBound - from)..<($0.upperBound - from) }))
		}
		return lines
	}
}
