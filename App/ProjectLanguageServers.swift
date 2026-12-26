import AppKit

/// The language servers of a project. A file has one at most.
@MainActor
final class ProjectLanguageServers {
	let all: [LanguageServices]

	init(project: Project) {
		all = LanguageServerKind.allCases.map { LanguageServices($0, project: project) }
	}

	/// The running server that has `doc` open, with its URI there.
	func endpoint(for doc: FileDocument) -> (server: LanguageServer, uri: String)? {
		for services in all {
			if let found = services.endpoint(for: doc) { return found }
		}
		return nil
	}

	/// Whether one of them has `doc` open (its diagnostics are in its text).
	func isTracking(_ doc: FileDocument) -> Bool { all.contains { $0.isTracking(doc) } }

	/// Diagnostics by URI of all files, also those not open.
	var problems: [String: PublishedDiagnostics] {
		all.reduce(into: [:]) { $0.merge($1.problems) { old, _ in old } }
	}

	/// How the positions of such diagnostics count characters.
	func encoding(ofProblemsIn file: URL) -> PositionEncoding {
		all.first { $0.problems[LanguageServices.uri(file)] != nil }?.positionEncoding ?? .utf16
	}

	var isRunning: Bool { all.contains { $0.status == .server(.running) } }

	/// The one whose state is worth seeing: what is wrong or at work first.
	var shown: LanguageServices? { all.first(where: \.needsAttention) ?? all.first { $0.status != .idle } }

	/// Symbols of the project matching `query`, from the running servers.
	func workspaceSymbols(_ query: String) async -> [WorkspaceSymbol] {
		async let first = all[0].workspaceSymbols(query)
		var found: [WorkspaceSymbol] = []
		for services in all.dropFirst() { found += await services.workspaceSymbols(query) }
		return await first + found
	}

	/// Adds to a move of a file or folder the imports that only a running server can resolve. `text` is that of a file that may change,
	/// with the places that are right already.
	func addImports(to edit: WorkspaceEdit, text: @escaping @Sendable (URL) -> (rope: Rope, settled: [Range<Int32>])?) async -> WorkspaceEdit {
		guard let move = edit.moves.first, !["php", "latte", "neon", "go"].contains(move.from.pathExtension.lowercased()) else { return edit }
		var result = edit
		for services in all {
			do {
				guard let found = try await services.imports(moving: move.from, to: move.to) else { continue }
				let before = result
				result = await Task.detached(priority: .userInitiated) {
					var edit = before
					edit.add(imports: found.edit, encoding: found.encoding, text: text)
					return edit
				}.value
			} catch {
				if !Task.isCancelled { result.remarks.append(Strings.sidebar.moveWithoutServer) }
			}
		}
		return result
	}

	func sync() { all.forEach { $0.sync() } }
	func scheduleSync() { all.forEach { $0.scheduleSync() } }
	func reload() { all.forEach { $0.reload() } }
	func close() { all.forEach { $0.close() } }
	func adopt(_ url: URL) { all.forEach { $0.adopt(url) } }
	func filesChanged(_ paths: [String]) { all.forEach { $0.filesChanged(paths) } }
	func refreshSemanticTokens() { all.forEach { $0.refreshSemanticTokens() } }
}
