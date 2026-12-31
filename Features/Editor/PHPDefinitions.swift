import Foundation

/// Definitions of the name at a byte offset of a file's current text.
typealias LocalDefinitions = @MainActor (Int, Rope) async -> [NavigationTarget]

/// Shows the database table or column that the name at a byte offset stands for, nil when it is none.
typealias LocalSchema = @MainActor (Int, Rope) async -> (@MainActor (DocumentWindow) -> Void)?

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

/// The changes that put the value of the variable at a byte offset in its place.
typealias LocalInline = @MainActor (Int, Rope) async throws -> [(range: Range<Int>, text: String)]

/// Moves the selected expression of a file's current text into something new.
struct LocalIntroduce {
	/// A constant or property, which changes only this file.
	let member: @MainActor (PHPIntroduce.Kind, Range<Int>, Rope) async throws -> PHPIntroduce
	let parameter: @MainActor (Range<Int>, Rope) async throws -> PreparedRename
}

/// A declaration about to be deleted, and what may still use it.
struct PreparedDeletion {
	let plan: PHPSafeDelete
	let usages: [NavigationTarget]
	let possible: [NavigationTarget]
}

/// Looks for what uses the declaration at a byte offset of a file's current text.
typealias LocalDeletion = @MainActor (Int, Rope) async throws -> PreparedDeletion

/// Documentation of the name at a byte offset of a file's current text.
typealias LocalHover = @MainActor (Int, Rope) async -> Markup?

/// The signatures of the call around a byte offset of a file's current text.
typealias LocalSignatures = @MainActor (Int, Rope) async -> SignatureHelp?

/// The proposals for the word at a byte offset of a file's current text.
typealias LocalCompletion = @MainActor (Int, Rope) async -> CompletionList

extension Project {
	/// Jump to definition in a PHP, NEON or Latte file of this project, answered by the project's index.
	func phpDefinitions(for doc: FileDocument) -> LocalDefinitions? {
		// Files, blocks and links of a template first, else the PHP inside it.
		let latte = doc.url?.pathExtension == "latte"
			? latteTargets(for: doc) {
				let found = $0.definitions(at: $1, source: $2, path: $3)
				return found.isEmpty ? LatteForms(owners: LatteOwners(navigation: $0)).definitions(at: $1, source: $2, path: $3) : found
			} : nil
		// The name of a template in PHP.
		let rendered = doc.url.map { PHPAutoload.isPHP($0.lastPathComponent) } == true
			? latteTargets(for: doc) { navigation, offset, source, path in
				let finder = PHPDefinition(index: navigation.index, path: path, unsaved: { _ in nil }, tree: PHPParser.parse(source))
				return finder.template(namedAt: offset, navigation.files).map { [.init($0)] } ?? []
			} : nil
		guard let context = phpContext(for: doc, includingNEON: true, includingLatte: true) else { return nil }
		let isNEON = doc.url.map { PHPReading.isNEON($0.lastPathComponent) } == true
		return { [weak self] offset, rope in
			if let found = await latte?(offset, rope), !found.isEmpty { return found }
			if let rendered, PHPUsages.contains(rope.bytes(in: rope.offset(ofLine: rope.line(containing: offset))..<offset) + rope.bytes(in: offset..<min(rope.byteCount, offset + 200)), Array(".latte".utf8)) {
				let found = await rendered(offset, rope)
				if !found.isEmpty { return found }
			}
			if latte == nil, let found = await self?.serviceDefinition(at: offset, in: rope, isNEON: isNEON), !found.isEmpty { return found }
			let query = context.query(self?.phpDatabase)
			return await Task.detached(priority: .userInitiated) {
				var texts = PHPTexts(query, rope)
				return query.definitions(at: offset, in: rope).compactMap { declaration in
					let range = Int(declaration.symbol.nameRange.lowerBound)..<Int(declaration.symbol.nameRange.upperBound)
					guard let text = texts.keptStored(declaration.path), range.upperBound <= text.byteCount else { return nil }
					return NavigationTarget(url: query.url(of: declaration.path), bytes: range, in: text)
				}
			}.value
		}
	}

	/// What shows the table or column named at a place of an SQL or PHP file or a template: in the tree of its open connection, else in the migrations.
	func schemaNavigation(for doc: FileDocument) -> LocalSchema? {
		guard let search = schemaSearch(for: doc) else { return nil }
		return { [weak self] offset, rope in
			guard let found = await search(offset, rope) else { return nil }
			return { [weak self] window in
				guard let target = self?.openDatabase?.target else {
					self?.migrations.show(found.table, column: found.column?.name, from: window)
					return
				}
				window.shell.show(rightSection: 0)
				self?.databaseBrowser.reveal(found.table, column: found.column?.name, in: target)
			}
		}
	}

	/// The description of the table or column at such a place.
	private func schemaHover(for doc: FileDocument) -> LocalHover? {
		guard let search = schemaSearch(for: doc) else { return nil }
		return { [weak self] offset, rope in
			guard let (table, column) = await search(offset, rope), let self else { return nil }
			guard let schema = await openSchema() else { return nil }
			// The migration that made it, without a connection.
			let origin = schema.migrations?.place(of: table, column: column?.name).map { [MarkupBlock.plain($0.path)] } ?? []
			guard let column else {
				return await Markup(blocks: SchemaDescription.table(table.displayName, schema.columns(table)) + origin)
			}
			// The keys may still be read.
			let keys = openDatabase.map { self.sqlSchema.database(of: $0.target, in: $0.session) } ?? migrations.database
			let referred = keys?.target(of: column.name, in: table.displayName)
			return Markup(blocks: SchemaDescription.column(column, of: table.displayName, target: referred) + origin)
		}
	}

	private func schemaSearch(for doc: FileDocument) -> (@MainActor (Int, Rope) async -> (table: SchemaTable, column: SchemaColumn?)?)? {
		guard openDatabase != nil || migrations.mayExist else { return nil }
		let language = doc.text.language?.name, isSQL = language == SyntaxLanguage.sql.name, isGo = language == SyntaxLanguage.go.name
		let php = isSQL || isGo ? nil : phpContext(for: doc, includingLatte: true)
		guard isSQL || isGo || php != nil else { return nil }
		return { [weak self] offset, rope in
			guard let self, rope.byteCount <= 1 << 19 || !isSQL, let schema = await openSchema() else { return nil }
			let query = php?.query(phpDatabase), dialect = schema.dialect
			let name = await Task.detached(priority: .userInitiated) { () -> SQLCompletion.SchemaName? in
				if let query { return query.schemaName(at: offset, in: rope, dialect: dialect) }
				if isGo {
					guard let statement = EmbeddedSQL.at(offset, inGo: rope.allBytes) else { return nil }
					return SQLCompletion.schemaName(in: statement.sql, at: offset - statement.range.lowerBound, dialect: dialect)
				}
				return SQLCompletion.schemaName(in: rope.allBytes, at: offset, dialect: dialect)
			}.value
			return await name?.find(in: schema.tables, columns: schema.columns)
		}
	}

	/// Usages of a table or column in the code of the project, nil when the database does not answer.
	func schemaUsages(of table: SchemaTable, column: String?, in target: DatabaseTarget) async -> [NavigationTarget]? {
		let indexer = startPHPIndex()
		guard let session = try? await databases.session(for: target), let structures = try? await session.structures(),
		      let tables = try? await session.tables() else { return nil }
		var more: [String: [SchemaColumn]] = [:]
		if table.isView { more[table.displayName] = await (try? session.columns(of: table)) ?? [] }
		let search = PHPSchemaUsages(of: table, column: column, in: structures, tables: tables, more: more, dialect: target.dialect)
		let (code, others) = await withCheckedContinuation { done in indexer.filesNamingTables { done.resume(returning: ($0, $1)) } }
		let query = PHPContext(indexer: indexer, paths: paths, url: url).query()
		return await Task.detached(priority: .userInitiated) {
			let texts = PHPTexts(query)
			var found = search.places(in: code, index: query.index, unsaved: { query.open[$0]?.allBytes }, read: { texts.stored($0)?.allBytes })
			for file in others {
				guard let text = texts.stored(file) else { continue }
				let places = file.hasSuffix(".go") ? search.places(inGo: text.allBytes) : search.places(inSQL: text.string)
				found += places.map { .init(path: file, range: Int32($0.lowerBound)..<Int32($0.upperBound)) }
			}
			var kept = texts
			return query.targets(of: found, &kept)
		}.value
	}

	/// From a presenter or control to its templates, and back.
	func latteCounterparts(for doc: FileDocument) -> LocalDefinitions? {
		guard let name = doc.url?.lastPathComponent,
		      name.hasSuffix(".latte") || name.hasSuffix("Presenter.php") || name.hasSuffix("Control.php") else { return nil }
		return latteTargets(for: doc) {
			let found = $0.counterparts(at: $1, source: $2, path: $3)
			return found.isEmpty && $3.hasSuffix(".latte") ? LatteOwners(navigation: $0).renderers(of: $3) : found
		}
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
			let files = await context.referencingFiles()
			return await Task.detached(priority: .userInitiated) {
				query.usages(at: offset, in: rope, files: files)
			}.value
		}
	}

	/// The call hierarchy of functions in the PHP files of this project.
	func phpCalls(for doc: FileDocument) -> PHPCalls? {
		phpContext(for: doc).map(PHPCalls.init)
	}

	/// Rename of a name in a file of this project. Only the project's own files change.
	func phpRename(for doc: FileDocument) -> LocalRename? {
		phpContext(for: doc, includingNEON: true, includingLatte: true)?.refactoring {
			try $0.rename(at: $1, in: $2, files: $3)
		} edit: {
			try $0.edit($1, to: $2)
		} sheet: {
			($0.name, nil)
		}
	}

	/// Rename of a template in the project tree with the places that name it, nil when there is no index.
	func latteRename(of url: URL) -> LocalRename? {
		guard url.pathExtension == "latte", let indexer = php, paths.relative(url.standardizedFileURL.path) != nil else { return nil }
		return PHPContext(indexer: indexer, paths: paths, url: url).refactoring { query, _, _, files in
			try query.renameTemplate(files: files)
		} edit: {
			try $0.edit($1, to: $2)
		} sheet: {
			($0.name, nil)
		}
	}

	/// Renames a file or folder in the project tree, or moves it when there is a `target` relative to the project, with the paths
	/// that lead to it and out of it. The field of the sheet holds the name or the whole path. Nil for what is not in the project.
	func pathMove(of url: URL, to target: String? = nil) -> LocalRename? {
		guard let path = paths.relative(url.standardizedFileURL.path), !path.isEmpty else { return nil }
		let name = LatteNavigation.name(path), paths = paths
		return { [weak self] _, _ in
			let files = await withCheckedContinuation { done in paths.whenReady { done.resume(returning: paths.trackedFiles().filter(paths.resolvesInside)) } }
			// The types in the files must be known, also when none of them has been opened yet.
			let indexer = files.contains(where: PHPAutoload.isPHP) ? self?.startPHPIndex() : nil
			if let indexer { await withCheckedContinuation { done in indexer.whenIdle { done.resume() } } }
			let query = PHPQuery(index: indexer?.index ?? PHPIndex(), paths: paths, path: path, open: PHPContext.open(in: paths))
			let (prepared, own) = await Task.detached(priority: .userInitiated) {
				(query.pathMove(files: files, isMove: target != nil), target == nil ? query.presenterFolder(of: path, files) : nil)
			}.value
			let settled = prepared.move.understood, known = Set(PHPQuery.own(files))
			let style = target.map { target in
				RenameSheet.Style(title: Strings.refactor.moveClassTitle(name: name), label: Strings.sidebar.movePath, hint: Strings.sidebar.moveHint,
				                  button: Strings.refactor.moveClassButton, field: target, isProposal: target != path)
			}
			return PreparedRename(name: name, style: style) { text in
				let folder = LatteNavigation.folder(path)
				guard target != nil || !text.contains("/") else { throw RPCError(code: 0, message: Strings.sidebar.invalidFileName(name: text)) }
				let new = target != nil || folder.isEmpty ? text : folder + "/" + text
				let edit = try await Task.detached(priority: .userInitiated) {
					try PHPQuery.explaining {
						if let own, text.hasSuffix(".php"), let edit = try query.edit(own, to: String(text.dropLast(".php".count))) { return edit }
						return try query.edit(prepared, to: new, isMove: target != nil)
					}
				}.value
				// The same files as those searched here.
				guard let servers = self?.languageServers else { return edit }
				return await servers.addImports(to: edit) { url in
					let file = PHPQuery.indexPath(url, in: paths)
					guard known.contains(file), let rope = PHPTexts(query).loaded(file) else { return nil }
					return (rope: rope, settled: settled[file] ?? [])
				}
			}
		}
	}

	/// Move Class of the type at a byte offset of a PHP file of this project.
	/// The field of the sheet holds the namespace.
	func phpMoveClass(for doc: FileDocument) -> LocalRename? {
		phpContext(for: doc, includingNEON: true, includingLatte: true)?.refactoring {
			try $0.moveClass(at: $1, in: $2, files: $3)
		} edit: {
			try $0.edit($1, to: $2)
		} sheet: { prepared in
			(prepared.move.name, RenameSheet.Style(
				title: Strings.refactor.moveClassTitle(name: prepared.move.name), label: Strings.refactor.moveClassField,
				hint: Strings.refactor.moveClassHint, button: Strings.refactor.moveClassButton, field: prepared.move.namespace))
		}
	}

	/// Change Signature of the function, method or constructor at a byte offset of a PHP file.
	/// The field of the sheet holds the parameters.
	func phpChangeSignature(for doc: FileDocument) -> LocalRename? {
		phpContext(for: doc)?.refactoring {
			try $0.changeSignature(at: $1, in: $2, files: $3)
		} edit: {
			try $0.edit($1, to: $2)
		} sheet: { prepared in
			(prepared.change.name, RenameSheet.Style(
				title: Strings.refactor.changeSignatureTitle(name: prepared.change.name), label: Strings.refactor.changeSignatureField,
				hint: Strings.refactor.changeSignatureHint, button: Strings.refactor.changeSignatureButton,
				field: prepared.change.list, allowsEmpty: true))
		}
	}

	/// Inline Variable in a PHP file, which needs no index to be complete.
	func phpInline(for doc: FileDocument) -> LocalInline? {
		guard let context = phpContext(for: doc) else { return nil }
		return { offset, rope in
			let query = context.query()
			return try await Task.detached(priority: .userInitiated) {
				try PHPQuery.explaining {
					try PHPInlineVariable.prepare(at: offset, source: rope.allBytes, path: query.path, index: query.index) {
						query.source(of: $0, asked: rope)
					}.edits
				}
			}.value
		}
	}

	/// Inline Method of the function or method at a byte offset. The sheet asks which calls change.
	func phpInlineMethod(for doc: FileDocument) -> LocalRename? {
		phpContext(for: doc, includingNEON: true, includingLatte: true)?.refactoring {
			try $0.inlineMethod(at: $1, in: $2, files: $3)
		} edit: {
			try $0.edit($1, onlyThis: $2 == "1")
		} sheet: { prepared in
			(prepared.method.name, RenameSheet.Style(
				title: Strings.refactor.inlineMethodTitle(name: prepared.method.name), label: Strings.refactor.inlineMethodCalls.label,
				hint: "", button: Strings.refactor.inlineMethodButton, field: "", isProposal: true,
				choices: [Strings.refactor.inlineMethodAll] + (prepared.method.isCall ? [Strings.refactor.inlineMethodOne] : [])))
		}
	}

	/// Extract Constant, Property and Parameter in a PHP file of this project.
	func phpIntroduce(for doc: FileDocument) -> LocalIntroduce? {
		guard let context = phpContext(for: doc) else { return nil }
		return LocalIntroduce { kind, selection, rope in
			_ = await context.referencingFiles() // the index is complete then
			let query = context.query()
			return try await Task.detached(priority: .userInitiated) {
				try PHPQuery.explaining { try query.introduce(kind, selection, in: rope) }
			}.value
		} parameter: { selection, rope in
			let refactoring = context.refactoring {
				try $0.introduceParameter(selection, at: $1, in: $2, files: $3)
			} edit: {
				try $0.edit($1.change, named: $2, introducing: $1.plan)
			} sheet: { prepared in
				(prepared.plan.suggestedName, RenameSheet.Style(
					title: Strings.menu.extractParameter.replacingOccurrences(of: "…", with: ""), label: Strings.refactor.introduceParameterName,
					hint: Strings.refactor.introduceParameterHint, button: Strings.refactor.changeSignatureButton,
					field: "$" + prepared.plan.suggestedName, isProposal: true))
			}
			return try await refactoring(selection.lowerBound, rope)
		}
	}

	/// Safe Delete of a declaration in a PHP file of this project.
	func phpSafeDelete(for doc: FileDocument) -> LocalDeletion? {
		guard let context = phpContext(for: doc) else { return nil }
		return { offset, rope in
			let files = await context.referencingFiles()
			let query = context.query()
			return try await Task.detached(priority: .userInitiated) {
				try PHPQuery.explaining { try query.safeDelete(at: offset, in: rope, files: files) }
			}.value
		}
	}

	/// Fixes and generated code in a PHP file of this project.
	func phpQuickActions(for doc: FileDocument) -> LocalQuickActions? {
		guard let url = doc.url, PHPAutoload.isPHP(url.lastPathComponent), let context = phpContext(for: doc) else { return nil }
		let knowsAll = context.indexer.knowsAllNames
		return { offset, rope in
			let query = context.query()
			return await Task.detached(priority: .userInitiated) {
				PHPQuickActions.actions(at: offset, in: rope.allBytes, path: query.path, index: query.index,
				                        unknownNames: knowsAll) { query.source(of: $0) }
			}.value
		}
	}

	/// Documentation of a name in a PHP file or template, and of a table or column of the open database also in an SQL file.
	func localHover(for doc: FileDocument) -> LocalHover? {
		guard let code = phpHover(for: doc) else { return schemaHover(for: doc) }
		return { [weak self] offset, rope in
			if let found = await code(offset, rope) { return found }
			return await self?.schemaHover(for: doc)?(offset, rope)
		}
	}

	private func phpHover(for doc: FileDocument) -> LocalHover? {
		guard let context = phpContext(for: doc, includingLatte: true) else { return nil }
		return { [weak self] offset, rope in
			let query = context.query(self?.phpDatabase), builtIn = context.indexer.builtInPath
			return await Task.detached(priority: .userInitiated) {
				let found = query.definitions(at: offset, in: rope)
				if let place = found.first, place.symbol.kind == .property, let given = query.given(at: offset, in: rope).first(where: { $0.declarations.contains(place) }) {
					return given.markup
				}
				return PHPHover.markup(for: found, manual: { declaration in
					declaration.path == builtIn ? PHPManual.page(of: declaration.symbol, among: query.index.symbols(in: declaration.path)) : nil
				}, source: { query.source(of: $0, asked: rope) }) ?? PHPHover.markup(for: query.rowMembers(at: offset, in: rope))
			}.value
		}
	}

	/// Parameters of the call around a place of a PHP file or template.
	func phpSignatures(for doc: FileDocument) -> LocalSignatures? {
		guard let context = phpContext(for: doc, includingLatte: true) else { return nil }
		return { [weak self] offset, rope in
			let query = context.query(self?.phpDatabase)
			return await Task.detached(priority: .userInitiated) {
				PHPSignatureHelp.find(at: offset, in: rope.allBytes, path: query.path, index: query.index, database: query.database,
				                      given: query.given(at: offset, in: rope), unsaved: { query.open[$0]?.allBytes }, source: { query.source(of: $0, asked: rope) })
			}.value
		}
	}

	/// Completion in a PHP file or Latte template of this project.
	func phpCompletion(for doc: FileDocument) -> LocalCompletion? {
		guard let context = phpContext(for: doc, includingLatte: true) else { return nil }
		return { [weak self] offset, rope in
			let query = context.query(self?.phpDatabase)
			let (found, string) = await Task.detached(priority: .userInitiated) {
				let string = query.stringContext(at: offset, in: rope)
				return (string == nil ? query.proposals(at: offset, in: rope) : PHPProposals(), string)
			}.value
			guard let self else { return CompletionList(.null) }
			if let string { return await stringCompletion(string) }
			var proposals = found
			let columns = await columns(of: found.tables)
			let named = Set(found.items.filter { $0.kind == .property }.map(\.label))
			proposals.items.insert(contentsOf: columns.filter { !named.contains($0.label) }.map {
				PHPProposal(label: $0.label, kind: .property, detail: $0.detail, filterText: $0.label, insertText: $0.label)
			}, at: 0)
			return proposals.list(in: rope)
		}
	}

	/// Checks the open PHP files of the project against its index again.
	func inspectPHP() {
		for doc in FileDocument.all { inspectPHP(doc) }
	}

	/// Has the index report unknown names and unused imports of a file of the project itself.
	func inspectPHP(_ doc: FileDocument) {
		for analysis in analyses { analysis.show(in: doc) }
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
		// As on the disk, where the index has its places from.
		let stored = PHPQuery(index: indexer.index, paths: paths, path: path, open: [:])
		doc.text.phpHints = { tree in
			PHPMemberInspector.hints(in: tree, path: path, index: indexer.index) { stored.source(of: $0) }
		}
		let services = netteServiceCache, root = self.url
		doc.text.serviceInspection = { tree in
			guard indexer.knowsAllNames, let services = await Self.services(from: services, indexer, root) else { return [] }
			return services.problems(in: tree, path: path, index: indexer.index) { NetteServiceCache.date($0.hasPrefix("/") ? URL(fileURLWithPath: $0) : root.appendingPathComponent($0)) }
		}
		doc.text.sqlInspection = { [weak self] statements in await self?.unknownNames(in: statements) ?? [] }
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

/// Who calls a function and what it calls, read from the current text of the files each time.
@MainActor
struct PHPCalls {
	nonisolated struct Row: Sendable {
		let item: PHPCallHierarchy.Item
		/// The first call of a caller, the declaration of anything else. nil when unknown.
		let target: NavigationTarget?
	}

	fileprivate let context: PHPContext

	func item(at offset: Int, in rope: Rope) async -> Row? {
		_ = await context.referencingFiles() // the index is complete then
		let query = context.query()
		return await Task.detached(priority: .userInitiated) {
			var texts = PHPTexts(query, rope)
			let item = PHPCallHierarchy(index: query.index) { [texts] in texts.stored($0)?.allBytes }
				.item(at: offset, source: rope.allBytes, path: query.path)
			return item.map { query.row($0, at: $0.nameRange, &texts) }
		}.value
	}

	func callers(of item: PHPCallHierarchy.Item) async -> [Row] {
		let files = await context.referencingFiles()
		let query = context.query()
		return await Task.detached(priority: .userInitiated) {
			var texts = PHPTexts(query)
			return PHPCallHierarchy(index: query.index) { [texts] in texts.stored($0)?.allBytes }
				.callers(of: item, files: files).map { query.row($0, at: $0.calls.first, &texts) }
		}.value
	}

	func callees(of item: PHPCallHierarchy.Item) async -> [Row] {
		let query = context.query()
		return await Task.detached(priority: .userInitiated) {
			var texts = PHPTexts(query)
			return PHPCallHierarchy(index: query.index) { [texts] in texts.stored($0)?.allBytes }
				.callees(of: item).map { query.row($0, at: $0.nameRange, &texts) }
		}.value
	}
}

/// A PHP file about to be asked about.
@MainActor
private struct PHPContext {
	let indexer: PHPIndexer
	let paths: PathIndex
	let url: URL

	/// What a request needs, taken at the time of asking. `database` tells the columns of rows, not for changes of the code.
	func query(_ database: PHPDatabase? = nil) -> PHPQuery {
		PHPQuery(index: indexer.index, paths: paths, path: PHPQuery.indexPath(url, in: paths), open: Self.open(in: paths), database: database)
	}

	/// Unsaved files count as they are in the editor.
	static func open(in paths: PathIndex) -> [String: Rope] {
		var open: [String: Rope] = [:]
		for other in FileDocument.all where other.isEdited {
			guard let url = other.url else { continue }
			open[PHPQuery.indexPath(url, in: paths)] = other.text.rope
		}
		return open
	}

	/// The project's files that may name its PHP declarations.
	func referencingFiles() async -> [String] {
		await withCheckedContinuation { done in
			indexer.referencingFiles { done.resume(returning: $0) }
		}
	}

	/// Its scripts, styles and pages, which may name actions and snippets.
	private func pages() async -> [String] {
		await withCheckedContinuation { done in
			indexer.pages { done.resume(returning: $0) }
		}
	}

	/// A refactoring that asks for one text (a new name, namespace, parameters): `prepare` finds the
	/// places, `edit` makes the changes for the text, both off the main thread. A refusal comes out as
	/// an error with its message. `sheet` gives the name shown and the words of the sheet.
	func refactoring<Prepared: Sendable>(
		_ prepare: @escaping @Sendable (PHPQuery, Int, Rope, [String]) throws -> Prepared,
		edit: @escaping @Sendable (PHPQuery, Prepared, String) throws -> WorkspaceEdit,
		sheet: @escaping @MainActor (Prepared) -> (name: String, style: RenameSheet.Style?)
	) -> LocalRename {
		{ offset, rope in
			var asked = query()
			asked.pages = await pages().filter(paths.resolvesInside)
			let query = asked
			// A link out of the project is never written.
			let files = await referencingFiles().filter(paths.resolvesInside)
			let prepared = try await Task.detached(priority: .userInitiated) {
				try PHPQuery.explaining { try prepare(query, offset, rope, files) }
			}.value
			let (name, style) = sheet(prepared)
			return PreparedRename(name: name, style: style) { text in
				try await Task.detached(priority: .userInitiated) {
					try PHPQuery.explaining { try edit(query, prepared, text) }
				}.value
			}
		}
	}
}

/// Why a refactoring was refused, in the words for the user.
private protocol PHPRefusal: Error {
	nonisolated var message: String { get }
}

/// The texts one request works with: those of the editors, the rest from disk.
nonisolated private struct PHPTexts {
	private var ropes: [String: Rope]
	private let query: PHPQuery

	/// `rope` is the current text of the asked file.
	init(_ query: PHPQuery, _ rope: Rope) {
		self.query = query
		ropes = query.open
		ropes[query.path] = rope
	}

	init(_ query: PHPQuery) {
		self.query = query
		ropes = query.open
	}

	/// The text of a file as stored, the way the index reads it. Not kept: a search reads the whole project.
	func stored(_ file: String) -> Rope? {
		ropes[file] ?? query.data(of: file).map { Rope(bytes: [UInt8]($0)) }
	}

	/// The same, kept for the next question.
	mutating func keptStored(_ file: String) -> Rope? {
		let rope = stored(file)
		ropes[file] = rope
		return rope
	}

	/// The text of a file as the editor would load it (encoding, line endings), so positions fit it.
	func loaded(_ file: String) -> Rope? {
		ropes[file] ?? query.data(of: file).map { Rope(bytes: [UInt8](TextFile.load($0).text.utf8)) }
	}

	/// The same, kept.
	mutating func edited(_ file: String) -> Rope? {
		let rope = loaded(file)
		ropes[file] = rope
		return rope
	}

	func kept(where isWanted: (String) -> Bool) -> [String: Rope] { ropes.filter { isWanted($0.key) } }
}

nonisolated private extension Rope {
	var allBytes: [UInt8] { bytes(in: 0..<byteCount) }
}

nonisolated private struct PHPQuery: Sendable {
	let index: PHPIndex
	let paths: PathIndex
	/// The asked file, as listed in the index.
	let path: String
	let open: [String: Rope]
	var database: PHPDatabase?
	var pages: [String] = []

	/// Templates are led to places in the code, which may not be saved.
	private var currentIndex: PHPIndex { index.with(unsaved: open.filter { PHPAutoload.isPHP($0.key) }.mapValues(\.allBytes)) }

	/// Turns a refusal into an error that says its message.
	static func explaining<T>(_ work: () throws -> T) throws -> T {
		do { return try work() } catch let refusal as any PHPRefusal { throw RPCError(code: 0, message: refusal.message) }
	}

	/// The content of a file on disk, nil when it is no regular file or too large.
	func data(of file: String) -> Data? { BoundedRead.data(url(of: file), limit: PHPIndexer.maxFileSize) }

	/// The text of a file of the editors or the disk, of the asked one `rope`.
	func source(of file: String, asked rope: Rope? = nil) -> [UInt8]? {
		if let rope, file == path { return rope.allBytes }
		return open[file]?.allBytes ?? data(of: file).map { [UInt8]($0) }
	}

	func definitions(at offset: Int, in rope: Rope) -> [PHPIndex.Declaration] {
		guard path.hasSuffix(".latte") else {
			return PHPDefinition.find(at: offset, source: rope.allBytes, path: path, index: index, database: database) { open[$0]?.allBytes }
		}
		let filters = LatteFilters(owners: owners(rope)).definitions(at: offset, source: rope.allBytes)
		if !filters.isEmpty { return filters }
		return LatteCode.definitions(at: offset, template: rope.allBytes, path: path, index: index, database: database, given: given(at: offset, in: rope)) {
			open[$0]?.allBytes
		}
	}

	func rowMembers(at offset: Int, in rope: Rope) -> [PHPDefinition.RowMember] {
		guard let database else { return [] }
		if path.hasSuffix(".latte") {
			return LatteCode.rowMembers(at: offset, template: rope.allBytes, path: path, index: index, database: database, given: given(at: offset, in: rope)) { open[$0]?.allBytes }
		}
		return PHPDefinition.rowMembers(at: offset, source: rope.allBytes, path: path, index: index, database: database) { open[$0]?.allBytes }
	}

	func schemaName(at offset: Int, in rope: Rope, dialect: SQLStatements.Dialect) -> SQLCompletion.SchemaName? {
		if path.hasSuffix(".latte") {
			return LatteCode.schemaName(at: offset, template: rope.allBytes, path: path, index: index, database: database, dialect: dialect, given: given(at: offset, in: rope)) { open[$0]?.allBytes }
		}
		return PHPDefinition.schemaName(at: offset, source: rope.allBytes, path: path, index: index, database: database, dialect: dialect) { open[$0]?.allBytes }
	}

	/// The links, forms, fields, files, blocks and filters of the template `rope` that lead nowhere.
	func brokenLinks(in rope: Rope, files: [String]) -> [PHPInspection] {
		let navigation = navigation(PHPTexts(self, rope), files: files), source = rope.allBytes
		let owners = LatteOwners(navigation: navigation) { open[$0]?.allBytes }
		return navigation.brokenLinks(source: source, path: path) + LatteForms(owners: owners).problems(source: source, path: path)
			+ LatteFilters(owners: owners).problems(source: source, path: path) { file in
				// What is made on the way, as in `temp`, may not be there yet.
				paths.isIgnored(folder: LatteNavigation.folder(file)) || FileManager.default.fileExists(atPath: paths.root.appendingPathComponent(file).path)
			}
	}

	private func navigation(_ texts: PHPTexts, files: [String]) -> LatteNavigation {
		LatteNavigation(files: Set(files + [path]), index: currentIndex) { texts.stored($0)?.allBytes }
	}

	func targets(at offset: Int, in rope: Rope, files: [String],
	             _ find: (LatteNavigation, Int, [UInt8], String) -> [LatteNavigation.Target]) -> [NavigationTarget] {
		let texts = PHPTexts(self, rope)
		return find(navigation(texts, files: files), offset, rope.allBytes, path).compactMap { target in
			guard let text = texts.stored(target.path), target.range.upperBound <= text.byteCount else { return nil }
			return NavigationTarget(url: url(of: target.path), bytes: target.range, in: text)
		}
	}

	/// What the string at the place may hold, nil outside of strings and in templates.
	func stringContext(at offset: Int, in rope: Rope) -> PHPStringContext? {
		guard !path.hasSuffix(".latte") else { return nil }
		return PHPStringContext.find(at: offset, source: rope.allBytes, path: path, index: index, database: database) { open[$0]?.allBytes }
	}

	func usages(at offset: Int, in rope: Rope, files: [String]) -> [NavigationTarget] {
		var texts = PHPTexts(self, rope)
		let owners = LatteOwners(navigation: navigation(texts, files: files)) { open[$0]?.allBytes }
		if let variable = LatteVariables(at: offset, source: rope.allBytes, path: path, owners: owners)?.usages(), !variable.isEmpty { return targets(of: variable, &texts) }
		let found = PHPUsages.find(at: offset, source: rope.allBytes, path: path, index: index, files: files) {
			texts.stored($0)?.allBytes
		}
		// A property may hold the value of a field.
		let fields = LatteFields(at: offset, source: rope.allBytes, path: path, owners: owners)?.usages() ?? []
		let more = fields.filter { field in !found.contains { $0.path == field.path && $0.range.overlaps(field.range) } }
		return targets(of: more.isEmpty ? found : (found + more).sorted { ($0.path, $0.range.lowerBound) < ($1.path, $1.range.lowerBound) }, &texts)
	}

	func targets(of usages: [PHPUsages.Usage], _ texts: inout PHPTexts) -> [NavigationTarget] {
		usages.compactMap { usage in
			let range = Int(usage.range.lowerBound)..<Int(usage.range.upperBound)
			guard let text = texts.keptStored(usage.path), range.upperBound <= text.byteCount else { return nil }
			return NavigationTarget(url: url(of: usage.path), bytes: range, in: text)
		}
	}

	func safeDelete(at offset: Int, in rope: Rope, files: [String]) throws -> PreparedDeletion {
		var texts = PHPTexts(self, rope)
		let plan = try PHPSafeDelete.prepare(at: offset, source: rope.allBytes, path: path, index: index, files: files) { [texts] in
			texts.stored($0)?.allBytes
		}
		return PreparedDeletion(plan: plan, usages: targets(of: plan.usages, &texts), possible: targets(of: plan.possible, &texts))
	}

	func row(_ item: PHPCallHierarchy.Item, at place: Range<Int32>?, _ texts: inout PHPTexts) -> PHPCalls.Row {
		guard let path = item.path, let place, let text = texts.keptStored(path), Int(place.upperBound) <= text.byteCount else {
			return .init(item: item, target: nil)
		}
		return .init(item: item, target: NavigationTarget(url: url(of: path), bytes: Int(place.lowerBound)..<Int(place.upperBound), in: text))
	}

	/// The places of a rename with the texts they are in.
	struct Rename {
		enum Found {
			case code(PHPRename)
			case template(LatteRename)
		}

		let found: Found
		var presenter: Presenter?
		var folder: PresenterFolder?
		let texts: [String: Rope]
		var name: String {
			switch found {
			case .code(let rename): rename.name
			case .template(let rename): rename.name
			}
		}
	}

	func rename(at offset: Int, in rope: Rope, files: [String]) throws -> Rename {
		var texts = PHPTexts(self, rope)
		let source = rope.allBytes
		if let rename = try template(files, &texts, { try $0.prepare(at: offset, source: source, path: path) }) { return rename }
		let rename = try PHPRename.prepare(at: offset, source: source, path: path, index: index, files: files) {
			texts.edited($0)?.allBytes
		}
		var wanted = Set(rename.places.keys).union(rename.possible.map(\.path))
		// The class may be in another file than the one asked in.
		let file = rename.ownFiles.count == 1 ? rename.ownFiles[0] : nil, folder = file.flatMap { presenterFolder(of: $0, files + pages) }
		let presenter = file.flatMap { self.presenter($0, files, pages, &texts) }
		if let presenter { wanted.formUnion(presenter.files) }
		for file in wanted { _ = texts.edited(file) }
		return Rename(found: .code(rename), presenter: presenter, folder: folder, texts: texts.kept(where: wanted.contains))
	}

	/// The folder of a presenter that has its name, `Product/ProductPresenter.php`, by which Nette finds the class. Both change together.
	struct PresenterFolder {
		let query: PHPQuery
		let places: PathPlaces
	}

	func presenterFolder(of file: String, _ files: [String]) -> PresenterFolder? {
		let folder = LatteNavigation.folder(file)
		guard !folder.isEmpty, LatteNavigation.name(file) == LatteNavigation.name(folder) + "Presenter.php" else { return nil }
		let query = PHPQuery(index: index, paths: paths, path: folder, open: open), places = query.pathMove(files: files, isMove: false)
		return places.own == file ? PresenterFolder(query: query, places: places) : nil
	}

	/// Nil when `type` is not another name of a presenter, or its folder cannot have the name, as `List`.
	func edit(_ folder: PresenterFolder, to type: String) throws -> WorkspaceEdit? {
		let path = folder.query.path, parent = LatteNavigation.folder(path)
		guard let new = LattePresenter.name(of: type), new != LatteNavigation.name(path), PHPRename.isIdentifier(new) else { return nil }
		let edit = try folder.query.edit(folder.places, to: (parent.isEmpty ? "" : parent + "/") + new, isMove: false)
		return edit.moves.count > 1 ? edit : nil
	}

	/// What changes with the class of a presenter, and its templates.
	struct Presenter {
		struct Change {
			var edits: [String: [PHPMoveClass.Edit]] = [:]
			var possible: [PossibleChange] = []
			var replaced: Set<String> = []
			var moves: [String: String] = [:]
		}

		let names: LattePresenter
		let templates: [PathMove]
		var files: Set<String> { Set(names.places.keys).union(names.possible.map(\.path)).union(templates.flatMap(\.files)) }

		/// Nil when `type` is no longer the name of a presenter. Its templates stay when it goes to another folder.
		func change(to type: String, movesTemplates: Bool, exists: (String) -> Bool) throws -> Change? {
			guard let new = LattePresenter.name(of: type), new != names.name else { return nil }
			var result = Change(replaced: [names.name.lowercased()])
			result.edits = names.places.mapValues { $0.map { .init(range: $0, text: new) } }
			result.possible = names.possible.map { PossibleChange(place: $0, text: LattePresenter.text(new, $0.reason)) }
			for move in movesTemplates ? templates : [] {
				let target = names.target(of: move.path, for: new), plan = try move.plan(to: target)
				if target.lowercased() != move.path.lowercased(), exists(target) { throw PHPRename.Refusal.taken }
				result.edits.merge(plan.edits.mapValues { $0.map { .init(range: $0.range, text: $0.text) } }) { $0 + $1 }
				result.possible += plan.possible
				result.replaced.formUnion(plan.replaced)
				result.moves[move.path] = target
			}
			return result
		}
	}

	private func presenter(_ path: String, _ files: [String], _ pages: [String], _ texts: inout PHPTexts) -> Presenter? {
		let stored = texts
		var read = texts
		let navigation = LatteNavigation(files: Set(files), index: currentIndex) { read.edited($0)?.allBytes }
		let owners = LatteOwners(navigation: navigation) { open[$0]?.allBytes }
		guard let names = LattePresenter(path, owners: owners, pages: LattePages(files: pages) { stored.loaded($0)?.allBytes }) else { return nil }
		let templates = names.templates.map { PathMove($0, code: files, pages: pages, index: index) { read.edited($0)?.allBytes } }
		texts = read
		return Presenter(names: names, templates: templates)
	}

	private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: url(of: path).path) }

	func fileEdits(_ edits: [String: [PHPMoveClass.Edit]], _ texts: [String: Rope], _ replaced: Set<String>) -> [WorkspaceEdit.FileEdit] {
		edits.sorted { $0.key < $1.key }.compactMap { file, edits in
			guard let text = texts[file], !edits.isEmpty else { return nil }
			let list = edits.sorted { $0.range.lowerBound < $1.range.lowerBound }.map {
				TextEdit(range: text.lspRange(Int($0.range.lowerBound)..<Int($0.range.upperBound), encoding: .utf16), newText: $0.text)
			}
			return .init(uri: url(of: file).absoluteString, version: nil, edits: list, expected: nil, expectedTexts: replaced)
		}
	}

	/// The change of modules with that of a name, nil when there is nothing in them.
	private func joined(_ modules: LatteModules.Plan, _ change: Presenter.Change?, to result: inout WorkspaceEdit) -> Presenter.Change? {
		if modules.isLost { result.remarks.append(Strings.codeActions.presenterMapping) }
		if modules.isUnread { result.remarks.append(Strings.codeActions.presenterMappingInCode) }
		guard !modules.edits.isEmpty || !modules.possible.isEmpty else { return change }
		var joined = Presenter.Change(edits: modules.edits, possible: modules.possible + (change?.possible ?? []), replaced: modules.replaced.union(change?.replaced ?? []), moves: change?.moves ?? [:])
		for (file, edits) in change?.edits ?? [:] {
			joined.edits[file, default: []] += edits.filter { edit in modules.edits[file]?.contains { $0.range.overlaps(edit.range) } != true }
		}
		return joined
	}

	/// Adds what belongs to a presenter, `edits` are those of its class. `folder` is where it will be.
	private func add(_ presenter: LattePresenter?, _ change: Presenter.Change, _ texts: [String: Rope], to result: inout WorkspaceEdit, _ edits: [String: [PHPMoveClass.Edit]], replaced: Set<String>, folder: String? = nil) {
		let all = edits.merging(change.edits) { $0 + $1 }
		result.files = fileEdits(all, texts, replaced.union(change.replaced))
		result.moves += change.moves.sorted { $0.key < $1.key }.map { .init(from: url(of: $0.key), to: url(of: $0.value)) }
		result.remarks += change.moves.sorted { $0.key < $1.key }.map { Strings.codeActions.fileRenamed(name: $0.key, newName: LatteNavigation.name($0.value)) }
		result.remarks.append(Strings.codeActions.actionAddress)
		if let presenter, presenter.isInOwnFolder, folder == nil || folder == presenter.name { result.remarks.append(Strings.codeActions.presenterFolder(name: presenter.name)) }
		var kept: [PossibleChange] = []
		for item in change.possible where all[item.place.path]?.contains(where: { $0.range.overlaps(item.place.range) }) != true {
			if !kept.contains(where: { $0.place.path == item.place.path && $0.place.range.overlaps(item.place.range) }) { kept.append(item) }
		}
		let known = Set(result.possible.map(\.key))
		result.possible += possible(kept, texts).filter { !known.contains($0.key) }
	}

	func renameTemplate(files: [String]) throws -> Rename {
		var texts = PHPTexts(self)
		guard let rename = try template(files, &texts, { try $0.rename(template: path) }) else { throw PHPRename.Refusal.unknown }
		return rename
	}

	private func template(_ files: [String], _ texts: inout PHPTexts, _ prepare: (LatteRenaming) throws -> LatteRename?) throws -> Rename? {
		// Read by both, so only one of them keeps what it read.
		let stored = texts
		var read = texts
		let navigation = LatteNavigation(files: Set(files + [path]), index: currentIndex) { read.edited($0)?.allBytes }
		let owners = LatteOwners(navigation: navigation) { open[$0]?.allBytes }
		guard let rename = try prepare(LatteRenaming(owners: owners, pages: LattePages(files: pages) { stored.loaded($0)?.allBytes })) else { return nil }
		texts = read
		var wanted = Set(rename.places.keys).union(rename.possible.map(\.path))
		for method in rename.methods { wanted.formUnion(Array(method.places.keys) + method.possible.map(\.path)) }
		for file in wanted { _ = texts.edited(file) }
		return Rename(found: .template(rename), texts: texts.kept(where: wanted.contains))
	}

	func edit(_ prepared: Rename, to name: String) throws -> WorkspaceEdit {
		switch prepared.found {
		case .code(let rename): try edit(rename, prepared.texts, to: name, prepared.presenter, prepared.folder)
		case .template(let rename):
			// `actionShow` for `renderShow` says nothing about the action.
			if let method = rename.methods.first, method.name == rename.name, rename.action(in: name) == nil {
				try edit(method, prepared.texts, to: name)
			} else {
				try edit(rename, prepared.texts, to: name)
			}
		}
	}

	private func edit(_ rename: PHPRename, _ texts: [String: Rope], to name: String, _ presenter: Presenter? = nil, _ folder: PresenterFolder? = nil) throws -> WorkspaceEdit {
		let plan = try rename.plan(to: name)
		if let folder, let edit = try self.edit(folder, to: plan.name) { return edit }
		var result = edit(plan.edits, plan.moves, texts, uncertain: rename.hidden, expected: [rename.name.lowercased()]) { _ in plan.name }
		if plan.name != rename.name { result.possible = possible(rename.possible, texts) { _, _ in plan.name } }
		if let presenter, let change = try presenter.change(to: plan.name, movesTemplates: true, exists: exists) {
			add(presenter.names, change, texts, to: &result, plan.edits.mapValues { $0.map { .init(range: $0, text: plan.name) } }, replaced: [rename.name.lowercased()])
		}
		return result
	}

	private func edit(_ rename: LatteRename, _ texts: [String: Rope], to name: String) throws -> WorkspaceEdit {
		let plan = try rename.plan(to: name)
		// A link may leave the default action out.
		let expected: Set<String> = rename.kind == .action ? [rename.action.lowercased(), ""] : [rename.name.lowercased()]
		var result = edit(plan.edits, plan.moves, texts, uncertain: rename.hidden, expected: expected) { plan.text(replacing: $0) }
		if rename.isConvention { result.remarks.append(Strings.codeActions.templateFoundByName) }
		guard !plan.edits.isEmpty || !plan.moves.isEmpty || !rename.possible.isEmpty else { return result }
		if rename.kind == .action, rename.role == .action, plan.name != rename.action { result.remarks.append(Strings.codeActions.actionAddress) }
		if plan.name == (rename.kind == .action ? rename.action : rename.name) { return result }
		result.possible = possible(rename.possible, texts) { plan.text(replacing: $0, $1) }
		return result
	}

	private func possible(_ places: [PossiblePlace], _ texts: [String: Rope], _ new: (String, PossiblePlace.Reason) -> String) -> [WorkspaceEdit.Possible] {
		possible(places.map { place in
			let old = texts[place.path].map { $0.string(in: Int(place.range.lowerBound)..<Int(place.range.upperBound)) } ?? ""
			return PossibleChange(place: place, text: !place.reason.isChangeable ? nil : new(old, place.reason))
		}, texts)
	}

	func possible(_ changes: [PossibleChange], _ texts: [String: Rope]) -> [WorkspaceEdit.Possible] {
		changes.compactMap { change in
			let place = change.place
			guard let text = texts[place.path], Int(place.range.upperBound) <= text.byteCount else { return nil }
			let range = Int(place.range.lowerBound)..<Int(place.range.upperBound), old = text.string(in: range)
			let note = switch place.reason {
			case .elsewhere: Strings.codeActions.possibleElsewhere
			case .unknownType: Strings.codeActions.possibleUnknownType
			case .text: Strings.codeActions.possibleText
			case .address: Strings.codeActions.possibleAddress
			case .snippet: Strings.codeActions.possibleSnippet
			case .form: Strings.codeActions.possibleForm
			case .runTime: Strings.codeActions.possibleRunTime
			case .values: Strings.codeActions.possibleValues
			}
			return .init(url: url(of: place.path), edit: TextEdit(range: text.lspRange(range, encoding: .utf16), newText: change.text ?? old),
			             expected: old, note: note, isChangeable: change.text != nil)
		}
	}

	private func edit(_ edits: [String: [Range<Int32>]], _ moved: [String: String], _ texts: [String: Rope], uncertain: Int, expected: Set<String>,
	                  _ new: (String) -> String) -> WorkspaceEdit {
		let files = edits.sorted { $0.key < $1.key }.compactMap { file, ranges -> WorkspaceEdit.FileEdit? in
			guard let text = texts[file] else { return nil }
			let edits = ranges.sorted { $0.lowerBound < $1.lowerBound }.map {
				let range = Int($0.lowerBound)..<Int($0.upperBound)
				return TextEdit(range: text.lspRange(range, encoding: .utf16), newText: new(text.string(in: range)))
			}
			return .init(uri: url(of: file).absoluteString, version: nil, edits: edits, expected: nil, expectedTexts: expected)
		}
		var remarks = moved.sorted { $0.key < $1.key }.map {
			Strings.codeActions.fileRenamed(name: url(of: $0.key).lastPathComponent, newName: url(of: $0.value).lastPathComponent)
		}
		if uncertain > 0 { remarks.append(Strings.codeActions.uncertainPlaces(count: uncertain)) }
		let moves = moved.map { WorkspaceEdit.Move(from: url(of: $0.key), to: url(of: $0.value)) }
		return WorkspaceEdit(files: files, moves: moves, remarks: remarks)
	}

	/// The places of paths with the texts they are in, and the PHP files and templates there are. `own` is the file of the `presenter` that
	/// a folder is named by.
	typealias PathPlaces = (move: PathMove, namespaces: PHPMoveNamespaces, type: PHPRename?, presenter: Presenter?, modules: LatteModules?, own: String?, texts: [String: Rope], code: [String])

	/// Without what was installed.
	static func own(_ files: [String]) -> [String] {
		files.filter { !$0.split(separator: "/").contains("vendor") && !$0.split(separator: "/").contains("node_modules") }
	}

	func pathMove(files: [String], isMove: Bool) -> PathPlaces {
		let own = Self.own(files)
		let code = own.filter { PHPAutoload.isPHP($0) || $0.hasSuffix(".latte") || PHPReading.isNEON($0) }
		let pages = own.filter { file in
			let end = (file as NSString).pathExtension.lowercased()
			return LattePages.extensions.contains(end) && !file.contains(".min.") || PathMove.isSettings(file)
		}
		var texts = PHPTexts(self)
		let move = PathMove(path, code: code, pages: pages, index: index) { texts.loaded($0)?.allBytes }
		let byFolder = PHPMoveNamespaces(path, code: code, rules: PHPAutoload(root: paths.root).psr4, index: index) { texts.loaded($0)?.allBytes }
		var namespaces = byFolder
		var named = ownPresenter(code, &texts)
		if let found = named, !namespaces.ownFiles.contains(found.file) {
			// Not found by its folder, so only its own name makes the namespace change.
			let byName = PHPMoveNamespaces(path, code: code, rules: [found.rule], index: index) { texts.loaded($0)?.allBytes }
			if !isMove, byName.ownFiles.contains(found.file) { namespaces = byName } else { named = nil }
		}
		var type = named != nil || code.contains(path) ? typeOfFile(named?.file ?? path, code) { texts.loaded($0)?.allBytes } : nil
		var presenter = type == nil ? nil : self.presenter(named?.file ?? path, code, pages, &texts)
		// Templates beside its own folder would have to move too.
		if named != nil, presenter?.templates.isEmpty != true { (named, type, presenter, namespaces) = (nil, nil, nil, byFolder) }
		let modules = self.modules(namespaces.ownFiles, code, &texts)
		let wanted = move.files.union(namespaces.paths).union(type.map { Set($0.places.keys).union($0.possible.map(\.path)) } ?? []).union(presenter?.files ?? []).union(modules?.paths ?? [])
		for file in wanted { _ = texts.edited(file) }
		return (move, namespaces, type, presenter, modules, named?.file, texts.kept(where: wanted.contains), code)
	}

	/// The presenter `ProductPresenter` of the folder `Product` when Nette finds it by a namespace of that name, and what gives it the namespace.
	private func ownPresenter(_ code: [String], _ texts: inout PHPTexts) -> (file: String, rule: PHPAutoload.Rule)? {
		let name = LatteNavigation.name(path), file = path + "/" + name + "Presenter.php"
		guard code.contains(file), let type = index.symbols(in: file).first(where: { $0.kind == .classType && PHPDefinition.short($0.name) == name + "Presenter" }), !type.modifiers.contains(.abstract),
		      // For others in the folder the name is that of a module.
		      !code.contains(where: { $0 != file && PathMove.isInside($0, path) && $0.hasSuffix("Presenter.php") }) else { return nil }
		var read = texts
		let mapping = PresenterMapping(LatteNavigation(files: Set(code), index: currentIndex) { read.edited($0)?.allBytes })
		texts = read
		guard mapping?.needsNamespace(type.name) == true else { return nil }
		return (file, .init(prefix: type.name.split(separator: "\\").dropLast(2).joined(separator: "\\"), folder: LatteNavigation.folder(path)))
	}

	/// What names the module of presenters in the files when their namespace changes.
	private func modules(_ moved: Set<String>, _ files: [String], _ texts: inout PHPTexts) -> LatteModules? {
		var read = texts
		let navigation = LatteNavigation(files: Set(files), index: currentIndex) { read.edited($0)?.allBytes }
		let modules = LatteModules(moved: moved, owners: LatteOwners(navigation: navigation) { open[$0]?.allBytes })
		texts = read
		return modules
	}

	/// The type that has the name of the file, which is how it is found.
	private func typeOfFile(_ path: String, _ code: [String], read: @escaping (String) -> [UInt8]?) -> PHPRename? {
		guard path.hasSuffix(".php"), let source = read(path) else { return nil }
		let name = LatteNavigation.name(path).dropLast(".php".count)
		guard let type = PHPSymbolCollector.symbols(in: PHPParser.parse(source)).first(where: { PHPRename.kind(of: $0.kind) == .type && PHPDefinition.short($0.name) == name }),
		      let rename = try? PHPRename.prepare(at: Int(type.nameRange.lowerBound), source: source, path: path, index: index, files: code, read: read) else { return nil }
		return rename.kind == .type && rename.places[path] != nil ? rename : nil
	}

	/// The new name of the type when the file gets another name.
	private func typePlan(_ prepared: PathPlaces, to target: String) throws -> PHPRename.Plan? {
		let path = prepared.own ?? path, name = LatteNavigation.name(target) + (prepared.own == nil ? "" : "Presenter.php")
		guard let type = prepared.type, name.hasSuffix(".php"), name != LatteNavigation.name(path), PHPRename.isIdentifier(String(name.dropLast(4))) else { return nil }
		let plan = try type.plan(to: String(name.dropLast(4)))
		// Declared twice, so another file would have to follow.
		let folder = LatteNavigation.folder(path)
		return plan.moves == [path: (folder.isEmpty ? "" : folder + "/") + name] ? plan : nil
	}

	func edit(_ prepared: PathPlaces, to written: String, isMove: Bool) throws -> WorkspaceEdit {
		let name = LatteNavigation.name(path)
		var target = written.hasPrefix("/") ? String(written.dropFirst()) : written
		// A folder that is there means into it.
		if isMove, target.isEmpty || target.hasSuffix("/") || target != path && url(of: target).isFolder && target.lowercased() != path.lowercased() {
			while target.hasSuffix("/") { target.removeLast() }
			target = target.isEmpty ? name : target + "/" + name
		}
		let plan = try prepared.move.plan(to: target)
		if target == path { return WorkspaceEdit(files: []) }
		// A change of case names the same file on most disks.
		if target.lowercased() != path.lowercased(), FileManager.default.fileExists(atPath: url(of: target).path) { throw PathMove.Refusal.taken }
		guard paths.canCreateInside(target) else { throw PHPMoveClass.Refusal.folderOutsideProject }
		var type = try typePlan(prepared, to: target)
		let isRenamedOnly = LatteNavigation.folder(target) == LatteNavigation.folder(path)
		var namespaces = prepared.namespaces.plan(to: target, renamed: type.flatMap { type in prepared.type.map { ($0.name, type.name) } })
		if let own = prepared.own, type != nil, !namespaces.changed.contains(own) {
			// The presenter keeps its name when its folder is no longer a part of it.
			type = nil
			namespaces = prepared.namespaces.plan(to: target)
		}
		var edits = plan.edits.mapValues { $0.map { PHPMoveClass.Edit(range: $0.range, text: $0.text) } }.merging(namespaces.edits) { $0 + $1 }
		// A whole name that changes has the new one in it.
		for (file, ranges) in type?.edits ?? [:] {
			let whole = namespaces.edits[file, default: []].map(\.range)
			edits[file, default: []] += ranges.filter { range in !whole.contains { $0.overlaps(range) } }.map { .init(range: $0, text: type?.name ?? "") }
		}
		let replaced = plan.replaced.union(namespaces.replaced).union([""]).union(type == nil ? [] : [prepared.type?.name.lowercased() ?? ""])
		var change = try type.flatMap { try prepared.presenter?.change(to: $0.name, movesTemplates: isRenamedOnly && prepared.own == nil, exists: exists) }
		var remarks = [isMove ? Strings.sidebar.movesTo(name: name, path: target) : Strings.codeActions.fileRenamed(name: name, newName: LatteNavigation.name(target))]
		let classes = PathMove.misplacedClasses(from: path, to: target, in: prepared.code.filter { !namespaces.changed.contains($0) && (type == nil || !isRenamedOnly || $0 != path) }, index, PHPAutoload(root: paths.root).psr4)
		if classes > 0 { remarks.append(Strings.sidebar.moveKeepsNamespaces(count: classes)) }
		let navigation = LatteNavigation(files: Set(prepared.code), index: currentIndex) { source(of: $0) }
		if change?.moves.isEmpty != false, prepared.move.partsConvention(LatteOwners(navigation: navigation)) { remarks.append(Strings.sidebar.moveTemplatesByName) }
		// A `use` replaces nothing, which is why no text is among those replaced.
		var result = WorkspaceEdit(files: fileEdits(edits, prepared.texts, replaced), moves: [.init(from: url(of: path), to: url(of: target))], remarks: remarks)
		result.possible = possible(plan.possible + namespaces.possible, prepared.texts)
		if let type, let own = prepared.own {
			let file = type.name + ".php"
			if file.lowercased() != LatteNavigation.name(own).lowercased(), exists(path + "/" + file) { throw PathMove.Refusal.taken }
			result.moves.append(.init(from: url(of: own), to: url(of: target + "/" + file)))
			result.remarks.append(Strings.codeActions.fileRenamed(name: LatteNavigation.name(own), newName: file))
		}
		if let type, let rename = prepared.type {
			// The name in a path is one place for both.
			result.possible += possible(rename.possible.filter { place in !(plan.possible + namespaces.possible).contains { $0.place.path == place.path && $0.place.range.overlaps(place.range) } }, prepared.texts) { _, _ in type.name }
			if rename.hidden > 0 { result.remarks.append(Strings.codeActions.uncertainPlaces(count: rename.hidden)) }
		}
		// The whole name of a presenter has the new one in it.
		if let modules = prepared.modules?.plan(namespaces.types) { change = joined(modules, change, to: &result) }
		if let change { add(prepared.presenter?.names, change, prepared.texts, to: &result, edits, replaced: replaced, folder: LatteNavigation.name(prepared.own == nil ? LatteNavigation.folder(target) : target)) }
		return result
	}

	func moveClass(at offset: Int, in rope: Rope, files: [String]) throws -> (move: PHPMoveClass, modules: LatteModules?, texts: [String: Rope]) {
		var texts = PHPTexts(self, rope)
		let move = try PHPMoveClass.prepare(at: offset, source: rope.allBytes, path: path, index: index,
		                                    autoload: PHPAutoload(root: paths.root), files: files) {
			texts.edited($0)?.allBytes
		}
		let modules = modules([move.path], files, &texts), wanted = Set(move.paths).union(modules?.paths ?? [])
		for file in wanted { _ = texts.edited(file) }
		return (move, modules, texts.kept(where: wanted.contains))
	}

	func edit(_ prepared: (move: PHPMoveClass, modules: LatteModules?, texts: [String: Rope]), to namespace: String) throws -> WorkspaceEdit {
		let plan = try prepared.move.plan(to: namespace)
		// A PSR-4 folder may be a link out of the project.
		guard plan.moves.values.allSatisfy(paths.canCreateInside) else { throw PHPMoveClass.Refusal.folderOutsideProject }
		var remarks: [String] = []
		if let target = plan.moves[prepared.move.path] {
			remarks.append(Strings.refactor.moveClassFileMoves(path: target))
		} else {
			remarks.append(Strings.refactor.moveClassFileStays)
		}
		let moves = plan.moves.map { WorkspaceEdit.Move(from: url(of: $0.key), to: url(of: $0.value)) }
		// Insertions replace nothing.
		let replaced = plan.replaced.union([""])
		var result = WorkspaceEdit(files: fileEdits(plan.edits, prepared.texts, replaced), moves: moves, remarks: remarks)
		result.possible = possible(plan.possible, prepared.texts)
		let old = (prepared.move.namespace.isEmpty ? "" : prepared.move.namespace + "\\") + prepared.move.name
		if let modules = prepared.modules?.plan([old.lowercased(): plan.fullName]), let change = joined(modules, nil, to: &result) {
			add(nil, change, prepared.texts, to: &result, plan.edits, replaced: replaced)
		}
		return result
	}

	func changeSignature(at offset: Int, in rope: Rope, files: [String]) throws -> (change: PHPChangeSignature, texts: [String: Rope]) {
		var texts = PHPTexts(self, rope)
		let change = try PHPChangeSignature.prepare(at: offset, source: rope.allBytes, path: path, index: index, files: files) {
			texts.edited($0)?.allBytes
		}
		return (change, texts.kept(where: change.paths.contains))
	}

	func inlineMethod(at offset: Int, in rope: Rope, files: [String]) throws -> (method: PHPInlineMethod, texts: [String: Rope]) {
		var texts = PHPTexts(self, rope)
		let method = try PHPInlineMethod.prepare(at: offset, source: rope.allBytes, path: path, index: index, files: files) {
			texts.edited($0)?.allBytes
		}
		return (method, texts.kept(where: method.paths.contains))
	}

	func edit(_ prepared: (method: PHPInlineMethod, texts: [String: Rope]), onlyThis: Bool) throws -> WorkspaceEdit {
		let plan = try prepared.method.plan(onlyThis: onlyThis)
		let files = fileEdits(plan.edits, prepared.texts, replacing: plan.replaced)
		var remarks: [String] = []
		if plan.removesDeclaration {
			remarks.append(Strings.refactor.inlineMethodRemoves)
		} else if !onlyThis {
			remarks.append(plan.left > 0 ? Strings.refactor.inlineMethodStays(count: plan.left) : Strings.refactor.inlineMethodImplicit)
		}
		if plan.losesComments { remarks.append(Strings.refactor.inlineMethodComments) }
		return WorkspaceEdit(files: files, moves: [], remarks: remarks)
	}

	private func fileEdits(_ edits: [String: [PHPChangeSignature.Edit]], _ texts: [String: Rope],
	                       replacing replaced: Set<String>) -> [WorkspaceEdit.FileEdit] {
		edits.sorted { $0.key < $1.key }.compactMap { file, edits in
			guard let text = texts[file] else { return nil }
			let list = edits.map {
				TextEdit(range: text.lspRange(Int($0.range.lowerBound)..<Int($0.range.upperBound), encoding: .utf16), newText: $0.text)
			}
			return .init(uri: url(of: file).absoluteString, version: nil, edits: list, expected: nil, expectedTexts: replaced)
		}
	}

	func introduce(_ kind: PHPIntroduce.Kind, _ selection: Range<Int>, in rope: Rope) throws -> PHPIntroduce {
		try PHPIntroduce.prepare(kind, source: rope.allBytes, selection: selection, path: path, index: index) { source(of: $0, asked: rope) }
	}

	func introduceParameter(_ selection: Range<Int>, at offset: Int, in rope: Rope,
	                        files: [String]) throws -> (plan: PHPIntroduce, change: (change: PHPChangeSignature, texts: [String: Rope])) {
		let plan = try introduce(.parameter, selection, in: rope)
		return (plan, try changeSignature(at: plan.function ?? offset, in: rope, files: files))
	}

	func edit(_ prepared: (change: PHPChangeSignature, texts: [String: Rope]), named name: String,
	          introducing plan: PHPIntroduce) throws -> WorkspaceEdit {
		edit(prepared, by: try plan.edits(name: name, with: prepared.change))
	}

	func edit(_ prepared: (change: PHPChangeSignature, texts: [String: Rope]), to list: String) throws -> WorkspaceEdit {
		edit(prepared, by: try prepared.change.plan(to: list))
	}

	private func edit(_ prepared: (change: PHPChangeSignature, texts: [String: Rope]), by plan: PHPChangeSignature.Plan) -> WorkspaceEdit {
		let files = fileEdits(plan.edits, prepared.texts, replacing: plan.replaced)
		var remarks: [String] = []
		if plan.reordersProperties { remarks.append(Strings.refactor.changeSignaturePropertyOrder) }
		if prepared.change.byName > 0 { remarks.append(Strings.refactor.changeSignatureByName(count: prepared.change.byName)) }
		if prepared.change.hidden > 0 { remarks.append(Strings.codeActions.uncertainPlaces(count: prepared.change.hidden)) }
		if !prepared.change.checks.isEmpty {
			remarks.append(Strings.refactor.changeSignatureCheck(places: prepared.change.checks.joined(separator: ", ")))
		}
		var result = WorkspaceEdit(files: files, moves: [], remarks: remarks)
		result.possible = possible(plan.possible, prepared.texts)
		return result
	}

	func proposals(at offset: Int, in rope: Rope) -> PHPProposals {
		guard path.hasSuffix(".latte") else {
			return PHPCompletion.proposals(at: offset, source: rope.allBytes, path: path, index: index, database: database) { open[$0]?.allBytes }
		}
		let owners = owners(rope), source = rope.allBytes
		if let names = LatteForms(owners: owners).proposals(at: offset, source: source, path: path) ?? LatteBlocks(navigation: owners.navigation).proposals(at: offset, source: source, path: path) { return names }
		return LatteCode.proposals(at: offset, template: source, path: path, index: index, database: database, given: given(at: offset, in: rope, owners),
		                           ownFilters: LatteFilters(owners: owners).proposals) {
			open[$0]?.allBytes
		}
	}

	/// The code behind the template, read from the current text of the files.
	private func owners(_ rope: Rope) -> LatteOwners {
		let texts = PHPTexts(self, rope)
		return LatteOwners(navigation: navigation(texts, files: paths.trackedFiles().filter(Self.isOwnCode)), database: database) { open[$0]?.allBytes }
	}

	private static func isOwnCode(_ path: String) -> Bool {
		(path.hasSuffix(".latte") || PHPAutoload.isPHP(path) || PHPReading.isNEON(path)) && !path.split(separator: "/").contains("vendor")
	}

	/// The variables of the template at a place: those from its presenter, and `$form` and `$iterator` where they are.
	func given(at offset: Int, in rope: Rope, _ owners: LatteOwners? = nil) -> [LatteVariable] {
		guard path.hasSuffix(".latte") else { return [] }
		let owners = owners ?? self.owners(rope), source = rope.allBytes
		var result = owners.variables(of: path)
		let form = LatteForms(owners: owners).type(at: offset, source: source, path: path)
		if !form.isEmpty { result.append(LatteVariable(name: "form", type: form)) }
		if PHPUsages.contains(source, Array("foreach".utf8)) {
			result.append(LatteVariable(name: "iterator", type: PHPType(classes: ["Latte\\Essential\\CachingIterator"])))
		}
		return result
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

nonisolated extension PHPInlineVariable.Refusal: PHPRefusal {
	var message: String {
		switch self {
		case .noVariable: Strings.refactor.inlineNoVariable
		case .notOnce: Strings.refactor.inlineNotOnce
		case .reference: Strings.refactor.inlineReference
		case .outside: Strings.refactor.inlineOutside
		case .order: Strings.refactor.inlineOrder
		case .unused: Strings.refactor.inlineUnused
		case .comment: Strings.refactor.inlineComment
		}
	}
}

nonisolated extension PHPInlineMethod.Refusal: PHPRefusal {
	var message: String {
		switch self {
		case .unknown: Strings.refactor.inlineMethodUnknown
		case .outsideProject: Strings.refactor.safeDeleteOutsideProject
		case .unsupportedBody: Strings.refactor.inlineMethodUnsupported
		case .returns: Strings.refactor.inlineMethodReturns
		case .recursive: Strings.refactor.inlineMethodRecursive
		case .overridden: Strings.refactor.inlineMethodOverridden
		case .noCalls: Strings.refactor.inlineMethodNoCalls
		case .arguments: Strings.refactor.inlineMethodArguments
		case .place: Strings.refactor.inlineMethodPlace
		case .hidden: Strings.refactor.inlineMethodHidden
		}
	}
}

nonisolated extension PHPExtractVariable.Refusal: PHPRefusal {}

nonisolated extension PathMove.Refusal: PHPRefusal {
	var message: String {
		switch self {
		case .invalidPath: Strings.sidebar.moveInvalidPath
		case .taken: Strings.refactor.moveClassTargetExists
		case .intoItself: Strings.sidebar.moveIntoItself
		}
	}
}

nonisolated extension PHPIntroduce.Refusal: PHPRefusal {
	var message: String {
		switch self {
		case .notConstant: Strings.refactor.introduceNotConstant
		case .notInClass: Strings.refactor.introduceNotInClass
		case .notInFunction: Strings.refactor.introduceNotInFunction
		case .noProperties: Strings.refactor.introduceNoProperties
		case .noTraitConstants: Strings.refactor.introduceNoTraitConstants
		case .notReplaceable: Strings.refactor.introduceNotReplaceable
		case .loop: Strings.refactor.extractLoop
		case .insideClosure: Strings.refactor.introduceInsideClosure
		case .invalidName: Strings.refactor.introduceInvalidName
		case .taken: Strings.refactor.introduceTaken
		}
	}
}

nonisolated extension PHPSafeDelete.Refusal: PHPRefusal {
	var message: String {
		switch self {
		case .unknown: Strings.refactor.safeDeleteUnknown
		case .promoted: Strings.refactor.safeDeletePromoted
		case .outsideProject: Strings.refactor.safeDeleteOutsideProject
		}
	}
}

nonisolated extension PHPChangeSignature.Refusal: PHPRefusal {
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

nonisolated extension PHPMoveClass.Refusal: PHPRefusal {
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

nonisolated extension ClassRename.Nested: PHPRefusal {
	nonisolated var message: String { Strings.codeActions.nestedClass(name: parent) }
}

extension Project {
	/// Rename of the CSS class at a byte offset of a file's current text, nil when there is something else.
	func classRename(at offset: Int, of doc: FileDocument) -> LocalRename? {
		guard let path = classPath(of: doc), let found = cssClass(at: offset, of: doc), found.usages != nil else { return nil }
		let paths = paths
		return { [weak self] _, _ in
			guard let self else { throw CancellationError() }
			let (rename, texts) = try await searchWebFiles(asEdited: true) { files, packages, read in
				Swift.Result { () throws -> (ClassRename, [String: Rope]) in
					let rename = try PHPQuery.explaining { try StyleIndex(files: files, packages: packages, read: read).rename(found.name, from: path) }
					let texts = rename.files.compactMap { file in read(file).map { (file, Rope(bytes: $0)) } }
					return (rename, Dictionary(uniqueKeysWithValues: texts))
				}
			}.get()
			let query = PHPQuery(index: PHPIndex(), paths: paths, path: path, open: [:])
			return PreparedRename(name: rename.name) { name in
				try await Task.detached(priority: .userInitiated) { try PHPQuery.explaining { try query.edit(rename, texts, to: name) } }.value
			}
		}
	}
}

nonisolated private extension PHPQuery {
	func edit(_ rename: ClassRename, _ texts: [String: Rope], to name: String) throws -> WorkspaceEdit {
		let plan = try rename.plan(to: name)
		let edits = plan.edits.mapValues { $0.map { PHPMoveClass.Edit(range: Int32($0.range.lowerBound)..<Int32($0.range.upperBound), text: $0.text) } }
		let replaced = Set(plan.edits.flatMap { file, edits in edits.compactMap { edit in texts[file]?.string(in: edit.range).lowercased() } })
		var result = WorkspaceEdit(files: fileEdits(edits, texts, replaced))
		guard !result.files.isEmpty else { return result }
		result.possible = possible(zip(rename.possible, plan.possible).map { PossibleChange(place: $0, text: $1) }, texts)
		if !rename.unchanged.isEmpty {
			let names = rename.unchanged.prefix(3).joined(separator: ", ") + (rename.unchanged.count > 3 ? ", …" : "")
			result.remarks.append(Strings.codeActions.classUnchanged(files: names))
		}
		if rename.hidden > 0 { result.remarks.append(Strings.codeActions.uncertainPlaces(count: rename.hidden)) }
		return result
	}
}

nonisolated extension PHPRename.Refusal: PHPRefusal {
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
