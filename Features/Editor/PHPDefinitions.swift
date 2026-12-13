import Foundation

/// Definitions of the name at a byte offset of a file's current text.
typealias LocalDefinitions = @MainActor (Int, Rope) async -> [NavigationTarget]

/// Usages of the name at a byte offset of a file's current text, declarations included.
typealias LocalUsages = @MainActor (Int, Rope) async -> [NavigationTarget]

/// A name about to be renamed, and the changes for each new name.
struct PreparedRename {
	let name: String
	/// Other words for the sheet, as when moving a class.
	var style: RenameSheet.Style?
	let edit: @MainActor (String) async throws -> WorkspaceEdit?
}

/// Prepares renaming the name at a byte offset of a file's current text.
typealias LocalRename = @MainActor (Int, Rope) async throws -> PreparedRename

/// The quick actions at a byte offset of a file's current text.
typealias LocalQuickActions = @MainActor (Int, Rope) async -> [PHPQuickActions.Action]

/// Documentation of the name at a byte offset of a file's current text.
typealias LocalHover = @MainActor (Int, Rope) async -> Markup?

/// The proposals for the word at a byte offset of a file's current text.
typealias LocalCompletion = @MainActor (Int, Rope) async -> CompletionList

extension Project {
	/// Jump to definition in a PHP, NEON or Latte file of this project, answered by the project's index.
	func phpDefinitions(for doc: FileDocument) -> LocalDefinitions? {
		// Files, blocks and links of a template first, else the PHP inside it.
		let latte = doc.url?.pathExtension == "latte"
			? latteTargets(for: doc) { $0.definitions(at: $1, source: $2, path: $3) } : nil
		guard let context = phpContext(for: doc, includingNEON: true, includingLatte: true) else { return nil }
		return { offset, rope in
			if let found = await latte?(offset, rope), !found.isEmpty { return found }
			let query = context.query()
			return await Task.detached(priority: .userInitiated) {
				var ropes = query.open
				ropes[query.path] = rope
				return query.definitions(at: offset, in: rope).compactMap { declaration in
					let file = query.url(of: declaration.path)
					if ropes[declaration.path] == nil, let data = BoundedRead.data(file, limit: PHPIndexer.maxFileSize) {
						ropes[declaration.path] = Rope(bytes: [UInt8](data))
					}
					let range = Int(declaration.symbol.nameRange.lowerBound)..<Int(declaration.symbol.nameRange.upperBound)
					guard let text = ropes[declaration.path], range.upperBound <= text.byteCount else { return nil }
					return NavigationTarget(url: file, bytes: range, in: text)
				}
			}.value
		}
	}

	/// From a presenter or control to its templates, and back.
	func latteCounterparts(for doc: FileDocument) -> LocalDefinitions? {
		guard let name = doc.url?.lastPathComponent,
		      name.hasSuffix(".latte") || name.hasSuffix("Presenter.php") || name.hasSuffix("Control.php") else { return nil }
		return latteTargets(for: doc) { $0.counterparts(at: $1, source: $2, path: $3) }
	}

	private func latteTargets(
		for doc: FileDocument,
		_ find: @escaping @Sendable (LatteNavigation, Int, [UInt8], String) -> [LatteNavigation.Target]
	) -> LocalDefinitions? {
		guard let indexer = php, let url = doc.url else { return nil }
		let context = PHPContext(indexer: indexer, paths: paths, url: url)
		return { offset, rope in
			let query = context.query()
			let files = await withCheckedContinuation { done in
				context.indexer.templatesAndCode { done.resume(returning: $0) }
			}
			return await Task.detached(priority: .userInitiated) {
				query.targets(at: offset, in: rope, files: files, find)
			}.value
		}
	}

	/// Usages of a name in a file of this project, searched in the project's own files.
	func phpUsages(for doc: FileDocument) -> LocalUsages? {
		guard let context = phpContext(for: doc, includingNEON: true, includingLatte: true) else { return nil }
		return { offset, rope in
			let query = context.query()
			let files = await withCheckedContinuation { done in
				context.indexer.referencingFiles { done.resume(returning: $0) }
			}
			return await Task.detached(priority: .userInitiated) {
				query.usages(at: offset, in: rope, files: files)
			}.value
		}
	}

	/// Rename of a name in a file of this project. Only the project's own files change.
	func phpRename(for doc: FileDocument) -> LocalRename? {
		guard let context = phpContext(for: doc, includingNEON: true, includingLatte: true) else { return nil }
		return { offset, rope in
			let query = context.query()
			let files = await withCheckedContinuation { done in
				context.indexer.referencingFiles { done.resume(returning: $0) }
			}.filter(context.paths.resolvesInside) // a link out of the project is never written
			do {
				let rename = try await Task.detached(priority: .userInitiated) {
					try query.rename(at: offset, in: rope, files: files)
				}.value
				return PreparedRename(name: rename.rename.name) { name in
					try await Task.detached(priority: .userInitiated) {
						do {
							return try query.edit(rename, to: name)
						} catch let refusal as PHPRename.Refusal {
							throw RPCError(code: 0, message: refusal.message)
						}
					}.value
				}
			} catch let refusal as PHPRename.Refusal {
				throw RPCError(code: 0, message: refusal.message)
			}
		}
	}

	/// Move Class of the type at a byte offset of a PHP file of this project.
	/// The field of the sheet holds the namespace.
	func phpMoveClass(for doc: FileDocument) -> LocalRename? {
		guard let context = phpContext(for: doc, includingNEON: true, includingLatte: true) else { return nil }
		return { offset, rope in
			let query = context.query()
			let files = await withCheckedContinuation { done in
				context.indexer.referencingFiles { done.resume(returning: $0) }
			}.filter(context.paths.resolvesInside) // a link out of the project is never written
			do {
				let prepared = try await Task.detached(priority: .userInitiated) {
					try query.moveClass(at: offset, in: rope, files: files)
				}.value
				let style = RenameSheet.Style(
					title: Strings.refactor.moveClassTitle(name: prepared.move.name), label: Strings.refactor.moveClassField,
					hint: Strings.refactor.moveClassHint, button: Strings.refactor.moveClassButton, field: prepared.move.namespace)
				return PreparedRename(name: prepared.move.name, style: style) { namespace in
					try await Task.detached(priority: .userInitiated) {
						do {
							return try query.edit(prepared, to: namespace)
						} catch let refusal as PHPMoveClass.Refusal {
							throw RPCError(code: 0, message: refusal.message)
						}
					}.value
				}
			} catch let refusal as PHPMoveClass.Refusal {
				throw RPCError(code: 0, message: refusal.message)
			}
		}
	}

	/// Change Signature of the function, method or constructor at a byte offset of a PHP file.
	/// The field of the sheet holds the parameters.
	func phpChangeSignature(for doc: FileDocument) -> LocalRename? {
		guard let context = phpContext(for: doc) else { return nil }
		return { offset, rope in
			let query = context.query()
			let files = await withCheckedContinuation { done in
				context.indexer.referencingFiles { done.resume(returning: $0) }
			}.filter(context.paths.resolvesInside) // a link out of the project is never written
			do {
				let prepared = try await Task.detached(priority: .userInitiated) {
					try query.changeSignature(at: offset, in: rope, files: files)
				}.value
				let style = RenameSheet.Style(
					title: Strings.refactor.changeSignatureTitle(name: prepared.change.name), label: Strings.refactor.changeSignatureField,
					hint: Strings.refactor.changeSignatureHint, button: Strings.refactor.changeSignatureButton,
					field: prepared.change.list, allowsEmpty: true)
				return PreparedRename(name: prepared.change.name, style: style) { list in
					try await Task.detached(priority: .userInitiated) {
						do {
							return try query.edit(prepared, to: list)
						} catch let refusal as PHPChangeSignature.Refusal {
							throw RPCError(code: 0, message: refusal.message)
						}
					}.value
				}
			} catch let refusal as PHPChangeSignature.Refusal {
				throw RPCError(code: 0, message: refusal.message)
			}
		}
	}

	/// Fixes and generated code in a PHP file of this project.
	func phpQuickActions(for doc: FileDocument) -> LocalQuickActions? {
		guard let url = doc.url, PHPAutoload.isPHP(url.lastPathComponent), let context = phpContext(for: doc) else { return nil }
		let knowsAll = context.indexer.knowsAllNames
		return { offset, rope in
			let query = context.query()
			return await Task.detached(priority: .userInitiated) {
				PHPQuickActions.actions(at: offset, in: rope.bytes(in: 0..<rope.byteCount), path: query.path, index: query.index,
				                        unknownNames: knowsAll) { path in
					if let open = query.open[path] { return open.bytes(in: 0..<open.byteCount) }
					return BoundedRead.data(query.url(of: path), limit: PHPIndexer.maxFileSize).map { [UInt8]($0) }
				}
			}.value
		}
	}

	/// Documentation of a name in a PHP file or Latte template of this project.
	func phpHover(for doc: FileDocument) -> LocalHover? {
		guard let context = phpContext(for: doc, includingLatte: true) else { return nil }
		return { offset, rope in
			let query = context.query()
			return await Task.detached(priority: .userInitiated) {
				PHPHover.markup(for: query.definitions(at: offset, in: rope)) { path in
					if path == query.path { return rope.bytes(in: 0..<rope.byteCount) }
					if let open = query.open[path] { return open.bytes(in: 0..<open.byteCount) }
					return BoundedRead.data(query.url(of: path), limit: PHPIndexer.maxFileSize).map { [UInt8]($0) }
				}
			}.value
		}
	}

	/// Completion in a PHP file or Latte template of this project.
	func phpCompletion(for doc: FileDocument) -> LocalCompletion? {
		guard let context = phpContext(for: doc, includingLatte: true) else { return nil }
		return { offset, rope in
			let query = context.query()
			return await Task.detached(priority: .userInitiated) {
				query.proposals(at: offset, in: rope).list(in: rope)
			}.value
		}
	}

	/// Checks the open PHP files of the project against its index again.
	func inspectPHP() {
		for doc in FileDocument.all { inspectPHP(doc) }
	}

	/// Has the index report unknown names and unused imports of a file of the project itself.
	func inspectPHP(_ doc: FileDocument) {
		phpstan.show(in: doc)
		guard let indexer = php, let url = doc.url, contains(url),
		      let path = paths.relative(url.standardizedFileURL.path),
		      !path.split(separator: "/").contains("vendor") else { return }
		if PHPReading.isNEON(path) {
			doc.text.neonInspection = { source in
				indexer.knowsAllNames ? NEONInspection.problems(in: source, index: indexer.index) : []
			}
			doc.text.scheduleSyntaxCheck()
		}
		if url.pathExtension == "latte" {
			let context = PHPContext(indexer: indexer, paths: paths, url: url)
			doc.text.latteInspection = { source in
				guard indexer.knowsAllNames else { return [] }
				let query = await MainActor.run { context.query() }
				let files = await withCheckedContinuation { done in
					indexer.templatesAndCode { done.resume(returning: $0) }
				}
				return await Task.detached(priority: .utility) {
					query.brokenLinks(in: Rope(bytes: source), files: files)
				}.value
			}
			doc.text.scheduleSyntaxCheck()
		}
		guard PHPAutoload.isPHP(url.lastPathComponent) else { return }
		doc.text.phpInspection = { tree in
			PHPInspection.problems(in: tree, path: path, index: indexer.index, unknownNames: indexer.knowsAllNames)
		}
		doc.text.scheduleSyntaxCheck()
	}

	private func phpContext(for doc: FileDocument, includingNEON: Bool = false, includingLatte: Bool = false) -> PHPContext? {
		guard let indexer = php, let url = doc.url,
		      PHPAutoload.isPHP(url.lastPathComponent) || includingNEON && PHPReading.isNEON(url.lastPathComponent)
		      || includingLatte && url.pathExtension == "latte" else { return nil }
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
		let find = path.hasSuffix(".latte") ? LatteCode.definitions : PHPDefinition.find
		return find(offset, rope.bytes(in: 0..<rope.byteCount), path, index) { file in
			open[file].map { $0.bytes(in: 0..<$0.byteCount) }
		}
	}

	/// The links of the template `rope` that lead nowhere.
	func brokenLinks(in rope: Rope, files: [String]) -> [PHPInspection] {
		navigation(for: rope, files: files).0.brokenLinks(source: rope.bytes(in: 0..<rope.byteCount), path: path)
	}

	private func navigation(for rope: Rope, files: [String]) -> (LatteNavigation, (String) -> Rope?) {
		var ropes = open
		ropes[path] = rope
		func text(of file: String) -> Rope? {
			if let known = ropes[file] { return known }
			let url = url(of: file)
			guard let data = BoundedRead.data(url, limit: PHPIndexer.maxFileSize) else { return nil }
			return Rope(bytes: [UInt8](data))
		}
		let navigation = LatteNavigation(files: Set(files + [path]), index: index) { file in
			text(of: file).map { $0.bytes(in: 0..<$0.byteCount) }
		}
		return (navigation, text)
	}

	func targets(at offset: Int, in rope: Rope, files: [String],
	             _ find: (LatteNavigation, Int, [UInt8], String) -> [LatteNavigation.Target]) -> [NavigationTarget] {
		let (navigation, read) = navigation(for: rope, files: files)
		return find(navigation, offset, rope.bytes(in: 0..<rope.byteCount), path).compactMap { target in
			guard let text = read(target.path), target.range.upperBound <= text.byteCount else { return nil }
			return NavigationTarget(url: url(of: target.path), bytes: target.range, in: text)
		}
	}

	func usages(at offset: Int, in rope: Rope, files: [String]) -> [NavigationTarget] {
		var ropes = open
		ropes[path] = rope
		// Open files count as in the editor, the rest are read from disk.
		func text(of file: String) -> Rope? {
			if let known = ropes[file] { return known }
			let url = url(of: file)
			guard let data = BoundedRead.data(url, limit: PHPIndexer.maxFileSize) else { return nil }
			return Rope(bytes: [UInt8](data))
		}
		let found = PHPUsages.find(at: offset, source: rope.bytes(in: 0..<rope.byteCount), path: path, index: index,
		                           files: files) { file in
			guard let read = text(of: file) else { return nil }
			return read.bytes(in: 0..<read.byteCount)
		}
		return found.compactMap { usage in
			if ropes[usage.path] == nil { ropes[usage.path] = text(of: usage.path) }
			let range = Int(usage.range.lowerBound)..<Int(usage.range.upperBound)
			guard let text = ropes[usage.path], range.upperBound <= text.byteCount else { return nil }
			return NavigationTarget(url: url(of: usage.path), bytes: range, in: text)
		}
	}

	func rename(at offset: Int, in rope: Rope, files: [String]) throws -> (rename: PHPRename, texts: [String: Rope]) {
		var ropes = open
		ropes[path] = rope
		// Positions must fit the text as the editor loads it (encoding, line endings).
		func text(of file: String) -> Rope? {
			if let known = ropes[file] { return known }
			let url = url(of: file)
			guard let data = BoundedRead.data(url, limit: PHPIndexer.maxFileSize) else { return nil }
			let loaded = Rope(bytes: [UInt8](TextFile.load(data).text.utf8))
			ropes[file] = loaded
			return loaded
		}
		let rename = try PHPRename.prepare(at: offset, source: rope.bytes(in: 0..<rope.byteCount), path: path, index: index,
		                                   files: files) { file in
			text(of: file).map { $0.bytes(in: 0..<$0.byteCount) }
		}
		return (rename, ropes.filter { rename.places[$0.key] != nil })
	}

	func edit(_ prepared: (rename: PHPRename, texts: [String: Rope]), to name: String) throws -> WorkspaceEdit {
		let plan = try prepared.rename.plan(to: name)
		let files = plan.edits.sorted { $0.key < $1.key }.compactMap { file, ranges -> WorkspaceEdit.FileEdit? in
			guard let text = prepared.texts[file] else { return nil }
			let edits = ranges.map {
				TextEdit(range: text.lspRange(Int($0.lowerBound)..<Int($0.upperBound), encoding: .utf16), newText: plan.name)
			}
			return .init(uri: url(of: file).absoluteString, version: nil, edits: edits, expected: prepared.rename.name)
		}
		var remarks = plan.moves.sorted { $0.key < $1.key }.map {
			Strings.codeActions.fileRenamed(name: url(of: $0.key).lastPathComponent, newName: url(of: $0.value).lastPathComponent)
		}
		if prepared.rename.uncertain > 0 {
			remarks.append(Strings.codeActions.uncertainPlaces(count: prepared.rename.uncertain))
		}
		let moves = plan.moves.map { WorkspaceEdit.Move(from: url(of: $0.key), to: url(of: $0.value)) }
		return WorkspaceEdit(files: files, moves: moves, remarks: remarks)
	}

	func moveClass(at offset: Int, in rope: Rope, files: [String]) throws -> (move: PHPMoveClass, texts: [String: Rope]) {
		var ropes = open
		ropes[path] = rope
		func text(of file: String) -> Rope? {
			if let known = ropes[file] { return known }
			let url = url(of: file)
			guard let data = BoundedRead.data(url, limit: PHPIndexer.maxFileSize) else { return nil }
			let loaded = Rope(bytes: [UInt8](TextFile.load(data).text.utf8))
			ropes[file] = loaded
			return loaded
		}
		let move = try PHPMoveClass.prepare(at: offset, source: rope.bytes(in: 0..<rope.byteCount), path: path, index: index,
		                                    autoload: PHPAutoload(root: paths.root), files: files) { file in
			text(of: file).map { $0.bytes(in: 0..<$0.byteCount) }
		}
		return (move, ropes.filter { move.paths.contains($0.key) })
	}

	func edit(_ prepared: (move: PHPMoveClass, texts: [String: Rope]), to namespace: String) throws -> WorkspaceEdit {
		let plan = try prepared.move.plan(to: namespace)
		let files = plan.edits.sorted { $0.key < $1.key }.compactMap { file, edits -> WorkspaceEdit.FileEdit? in
			guard let text = prepared.texts[file] else { return nil }
			let list = edits.map {
				TextEdit(range: text.lspRange(Int($0.range.lowerBound)..<Int($0.range.upperBound), encoding: .utf16), newText: $0.text)
			}
			// Insertions replace nothing.
			return .init(uri: url(of: file).absoluteString, version: nil, edits: list, expected: nil,
			             expectedTexts: plan.replaced.union([""]))
		}
		// A PSR-4 folder may be a link out of the project.
		guard plan.moves.values.allSatisfy(paths.canCreateInside) else { throw PHPMoveClass.Refusal.folderOutsideProject }
		var remarks: [String] = []
		if let target = plan.moves[prepared.move.path] {
			remarks.append(Strings.refactor.moveClassFileMoves(path: target))
		} else {
			remarks.append(Strings.refactor.moveClassFileStays)
		}
		if prepared.move.uncertain > 0 { remarks.append(Strings.codeActions.uncertainPlaces(count: prepared.move.uncertain)) }
		if plan.unchanged > 0 { remarks.append(Strings.refactor.moveClassMentions(count: plan.unchanged)) }
		let moves = plan.moves.map { WorkspaceEdit.Move(from: url(of: $0.key), to: url(of: $0.value)) }
		return WorkspaceEdit(files: files, moves: moves, remarks: remarks)
	}

	func changeSignature(at offset: Int, in rope: Rope, files: [String]) throws -> (change: PHPChangeSignature, texts: [String: Rope]) {
		var ropes = open
		ropes[path] = rope
		func text(of file: String) -> Rope? {
			if let known = ropes[file] { return known }
			let url = url(of: file)
			guard let data = BoundedRead.data(url, limit: PHPIndexer.maxFileSize) else { return nil }
			let loaded = Rope(bytes: [UInt8](TextFile.load(data).text.utf8))
			ropes[file] = loaded
			return loaded
		}
		let change = try PHPChangeSignature.prepare(at: offset, source: rope.bytes(in: 0..<rope.byteCount), path: path, index: index,
		                                            files: files) { file in
			text(of: file).map { $0.bytes(in: 0..<$0.byteCount) }
		}
		return (change, ropes.filter { change.paths.contains($0.key) })
	}

	func edit(_ prepared: (change: PHPChangeSignature, texts: [String: Rope]), to list: String) throws -> WorkspaceEdit {
		let plan = try prepared.change.plan(to: list)
		let files = plan.edits.sorted { $0.key < $1.key }.compactMap { file, edits -> WorkspaceEdit.FileEdit? in
			guard let text = prepared.texts[file] else { return nil }
			let list = edits.map {
				TextEdit(range: text.lspRange(Int($0.range.lowerBound)..<Int($0.range.upperBound), encoding: .utf16), newText: $0.text)
			}
			return .init(uri: url(of: file).absoluteString, version: nil, edits: list, expected: nil, expectedTexts: plan.replaced)
		}
		var remarks: [String] = []
		if plan.reordersProperties { remarks.append(Strings.refactor.changeSignaturePropertyOrder) }
		if prepared.change.byName > 0 { remarks.append(Strings.refactor.changeSignatureByName(count: prepared.change.byName)) }
		if prepared.change.uncertain > 0 { remarks.append(Strings.codeActions.uncertainPlaces(count: prepared.change.uncertain)) }
		if !prepared.change.checks.isEmpty {
			remarks.append(Strings.refactor.changeSignatureCheck(places: prepared.change.checks.joined(separator: ", ")))
		}
		return WorkspaceEdit(files: files, moves: [], remarks: remarks)
	}

	func proposals(at offset: Int, in rope: Rope) -> PHPProposals {
		let propose = path.hasSuffix(".latte") ? LatteCode.proposals : PHPCompletion.proposals
		return propose(offset, rope.bytes(in: 0..<rope.byteCount), path, index) { file in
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

private extension PHPChangeSignature.Refusal {
	nonisolated var message: String {
		switch self {
		case .unknown: Strings.refactor.changeSignatureUnknown
		case .outsideProject: Strings.refactor.changeSignatureOutsideProject
		case .unsupported: Strings.refactor.changeSignatureUnsupported
		case .invalidList: Strings.refactor.changeSignatureInvalidList
		case .needsDefault(let name): Strings.refactor.changeSignatureNeedsDefault(name: name)
		case .inUse(let name): Strings.refactor.changeSignatureInUse(name: name)
		case .differs: Strings.refactor.changeSignatureDiffers
		case .hasSubclasses: Strings.refactor.changeSignatureHasSubclasses
		case .unsupportedCalls(let count): Strings.refactor.changeSignatureUnsupportedCalls(count: count)
		case .missingArgument: Strings.refactor.changeSignatureMissingArgument
		case .sideEffects: Strings.refactor.changeSignatureSideEffects
		case .comments: Strings.refactor.changeSignatureComments
		case .needsQualified: Strings.refactor.changeSignatureNeedsQualified
		}
	}
}

private extension PHPMoveClass.Refusal {
	nonisolated var message: String {
		switch self {
		case .unknown: Strings.refactor.moveClassUnknown
		case .outsideProject: Strings.refactor.moveClassOutsideProject
		case .notAlone: Strings.refactor.moveClassNotAlone
		case .invalidNamespace: Strings.refactor.moveClassInvalidNamespace
		case .sameNamespace: Strings.refactor.moveClassSameNamespace
		case .taken: Strings.refactor.moveClassTaken
		case .noFolder: Strings.refactor.moveClassNoFolder
		case .folderOutsideProject: Strings.refactor.moveClassFolderOutside
		case .targetExists: Strings.refactor.moveClassTargetExists
		}
	}
}

private extension PHPRename.Refusal {
	nonisolated var message: String {
		switch self {
		case .unknown: Strings.codeActions.cannotRename
		case .outsideProject: Strings.codeActions.declaredOutsideProject
		case .reserved: Strings.codeActions.reservedName
		case .invalidName: Strings.codeActions.invalidName
		case .taken: Strings.codeActions.nameTaken
		}
	}
}
