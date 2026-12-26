import Foundation

/// What a language server changes in other files when a file or folder gets another path, as imports by names that only it can resolve.
nonisolated extension LanguageServer {
	/// Whether it is worth asking.
	public var changesImports: Bool { capabilities["workspace"]?["fileOperations"]?["willRename"] != nil }

	/// The edits of files as they are before the move. A server that is still reading a large project may take longer than `limit`.
	public func imports(moving old: URL, to new: URL, limit: Duration = .seconds(10)) async throws -> WorkspaceEdit {
		// A folder must not end with `/`.
		func uri(_ url: URL) -> JSONValue { .string(URL(fileURLWithPath: url.standardizedFileURL.path, isDirectory: false).absoluteString) }
		let params: JSONValue = ["files": [["oldUri": uri(old), "newUri": uri(new)]]]
		return try await withThrowingTaskGroup(of: WorkspaceEdit.self) { group in
			group.addTask { WorkspaceEdit(try await self.request("workspace/willRenameFiles", params)) ?? WorkspaceEdit(files: []) }
			group.addTask {
				try await Task.sleep(for: limit)
				throw LSPError.notRunning
			}
			defer { group.cancelAll() }
			return try await group.next() ?? WorkspaceEdit(files: [])
		}
	}
}

nonisolated extension WorkspaceEdit {
	/// Adds the changed paths of `other` where this edit changes nothing yet, its own ones keep the way they were written.
	/// `text` is that of a file that may change, with the places where nothing is to be added. What no longer is a quoted text there is left out.
	public mutating func add(imports other: WorkspaceEdit, encoding: PositionEncoding, text: (URL) -> (rope: Rope, settled: [Range<Int32>])?) {
		for file in other.files {
			guard let url = file.url, let (rope, settled) = text(url) else { continue }
			let at = files.firstIndex { $0.url == url }
			var taken = at.map { files[$0].edits.map { rope.range(of: $0.range, encoding: .utf16) } } ?? []
			taken += settled.map { Int($0.lowerBound)..<Int($0.upperBound) }
			var edits: [TextEdit] = [], texts: Set<String> = []
			for edit in file.edits {
				let range = rope.range(of: edit.range, encoding: encoding)
				guard range.lowerBound > 0, range.upperBound < rope.byteCount, !range.isEmpty, !edit.newText.contains("\n") else { continue }
				let quotes = rope.bytes(in: range.lowerBound - 1..<range.lowerBound) + rope.bytes(in: range.upperBound..<range.upperBound + 1), old = rope.string(in: range)
				guard quotes[0] == quotes[1], "'\"`".utf8.contains(quotes[0]), old != edit.newText, !taken.contains(where: { $0.overlaps(range) }) else { continue }
				taken.append(range)
				texts.insert(old.lowercased())
				edits.append(TextEdit(range: rope.lspRange(range, encoding: .utf16), newText: edit.newText))
				// It is certain now.
				possible.removeAll { $0.url.standardizedFileURL == url && rope.range(of: $0.edit.range, encoding: .utf16).overlaps(range) }
			}
			guard !edits.isEmpty else { continue }
			if let at {
				files[at].edits.append(contentsOf: edits)
				files[at].expectedTexts = (files[at].expectedTexts ?? Set([files[at].expected?.lowercased()].compactMap(\.self))).union(texts)
			} else {
				files.append(FileEdit(uri: url.absoluteString, version: nil, edits: edits, expected: nil, expectedTexts: texts))
			}
		}
		files.sort { $0.uri < $1.uri }
	}
}
