import Foundation

/// Definitions of the name at a byte offset of a file's current text.
typealias LocalDefinitions = @MainActor (Int, Rope) async -> [NavigationTarget]

extension Project {
	/// Jump to definition in a PHP file of this project, answered by the project's index.
	func phpDefinitions(for doc: FileDocument) -> LocalDefinitions? {
		guard let indexer = php, let url = doc.url, PHPAutoload.isPHP(url.lastPathComponent) else { return nil }
		let paths = paths
		return { offset, rope in
			// Unsaved files count as they are in the editor.
			var open: [String: Rope] = [:]
			for other in FileDocument.all where other.isEdited {
				guard let url = other.url else { continue }
				open[Self.indexPath(url, in: paths)] = other.text.rope
			}
			let path = Self.indexPath(url, in: paths)
			return await Task.detached(priority: .userInitiated) {
				let found = PHPDefinition.find(at: offset, source: rope.bytes(in: 0..<rope.byteCount), path: path,
				                               index: indexer.index) { file in
					open[file].map { $0.bytes(in: 0..<$0.byteCount) }
				}
				var ropes = open
				ropes[path] = rope
				return found.compactMap { declaration in
					// Files outside the project (stubs) are listed by their absolute path.
					let file = declaration.path.hasPrefix("/")
						? URL(fileURLWithPath: declaration.path) : paths.root.appendingPathComponent(declaration.path)
					if ropes[declaration.path] == nil, let data = try? Data(contentsOf: file) {
						ropes[declaration.path] = Rope(bytes: [UInt8](data))
					}
					let range = Int(declaration.symbol.nameRange.lowerBound)..<Int(declaration.symbol.nameRange.upperBound)
					guard let text = ropes[declaration.path], range.upperBound <= text.byteCount else { return nil }
					return NavigationTarget(url: file, bytes: range, in: text)
				}
			}.value
		}
	}

	/// How the index lists a file: relative inside the project, absolute outside.
	private nonisolated static func indexPath(_ url: URL, in paths: PathIndex) -> String {
		let absolute = url.standardizedFileURL.path
		return paths.relative(absolute) ?? absolute
	}
}
