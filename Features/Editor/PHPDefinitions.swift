import Foundation

/// Definitions of the name at a byte offset of a file's current text.
typealias LocalDefinitions = @MainActor (Int, Rope) async -> [NavigationTarget]

/// Documentation of the name at a byte offset of a file's current text.
typealias LocalHover = @MainActor (Int, Rope) async -> Markup?

/// The proposals for the word at a byte offset of a file's current text.
typealias LocalCompletion = @MainActor (Int, Rope) async -> CompletionList

extension Project {
	/// Jump to definition in a PHP file of this project, answered by the project's index.
	func phpDefinitions(for doc: FileDocument) -> LocalDefinitions? {
		guard let context = phpContext(for: doc) else { return nil }
		return { offset, rope in
			let query = context.query()
			return await Task.detached(priority: .userInitiated) {
				var ropes = query.open
				ropes[query.path] = rope
				return query.definitions(at: offset, in: rope).compactMap { declaration in
					let file = query.url(of: declaration.path)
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

	/// Documentation of a name in a PHP file of this project.
	func phpHover(for doc: FileDocument) -> LocalHover? {
		guard let context = phpContext(for: doc) else { return nil }
		return { offset, rope in
			let query = context.query()
			return await Task.detached(priority: .userInitiated) {
				PHPHover.markup(for: query.definitions(at: offset, in: rope)) { path in
					if path == query.path { return rope.bytes(in: 0..<rope.byteCount) }
					if let open = query.open[path] { return open.bytes(in: 0..<open.byteCount) }
					return (try? Data(contentsOf: query.url(of: path))).map { [UInt8]($0) }
				}
			}.value
		}
	}

	/// Completion in a PHP file of this project.
	func phpCompletion(for doc: FileDocument) -> LocalCompletion? {
		guard let context = phpContext(for: doc) else { return nil }
		return { offset, rope in
			let query = context.query()
			return await Task.detached(priority: .userInitiated) {
				query.proposals(at: offset, in: rope).list(in: rope)
			}.value
		}
	}

	private func phpContext(for doc: FileDocument) -> PHPContext? {
		guard let indexer = php, let url = doc.url, PHPAutoload.isPHP(url.lastPathComponent) else { return nil }
		return PHPContext(indexer: indexer, paths: paths, url: url)
	}
}

/// A PHP file about to be asked about.
@MainActor
private struct PHPContext {
	let indexer: PHPIndexer
	let paths: PathIndex
	let url: URL

	/// What a request needs, taken at the time of asking.
	func query() -> PHPQuery {
		// Unsaved files count as they are in the editor.
		var open: [String: Rope] = [:]
		for other in FileDocument.all where other.isEdited {
			guard let url = other.url else { continue }
			open[PHPQuery.indexPath(url, in: paths)] = other.text.rope
		}
		return PHPQuery(index: indexer.index, paths: paths, path: PHPQuery.indexPath(url, in: paths), open: open)
	}
}

nonisolated private struct PHPQuery: Sendable {
	let index: PHPIndex
	let paths: PathIndex
	/// The asked file, as listed in the index.
	let path: String
	let open: [String: Rope]

	func definitions(at offset: Int, in rope: Rope) -> [PHPIndex.Declaration] {
		PHPDefinition.find(at: offset, source: rope.bytes(in: 0..<rope.byteCount), path: path, index: index) { file in
			open[file].map { $0.bytes(in: 0..<$0.byteCount) }
		}
	}

	func proposals(at offset: Int, in rope: Rope) -> PHPProposals {
		PHPCompletion.proposals(at: offset, source: rope.bytes(in: 0..<rope.byteCount), path: path, index: index) { file in
			open[file].map { $0.bytes(in: 0..<$0.byteCount) }
		}
	}

	/// Files outside the project (stubs) are listed by their absolute path.
	func url(of file: String) -> URL {
		file.hasPrefix("/") ? URL(fileURLWithPath: file) : paths.root.appendingPathComponent(file)
	}

	/// How the index lists a file: relative inside the project, absolute outside.
	static func indexPath(_ url: URL, in paths: PathIndex) -> String {
		let absolute = url.standardizedFileURL.path
		return paths.relative(absolute) ?? absolute
	}
}
