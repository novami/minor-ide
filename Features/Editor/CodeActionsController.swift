import AppKit
import MinorUI

/// Applies a `WorkspaceEdit`: open files change in their editors (one undo step each),
/// others are written at once like Replace in Files (previous versions in Local History).
@MainActor
enum WorkspaceEditor {
	/// Nil when applied, else what went wrong.
	static func apply(_ edit: WorkspaceEdit, encoding: PositionEncoding) -> String? {
		if edit.hasFileOperations { return Strings.codeActions.fileOperationsUnsupported }
		// All or nothing: a file edited since the server computed the change stops it.
		for f in edit.files {
			guard let url = f.url else { return Strings.codeActions.remoteFileUnsupported }
			if let version = f.version, let doc = FileDocument.document(for: url), doc.text.version != version {
				return Strings.codeActions.fileChangedNamed(name: url.lastPathComponent)
			}
		}
		// Without versions the text itself tells whether the places are still right.
		for f in edit.files {
			guard let url = f.url, f.expected != nil || f.expectedTexts != nil else { continue }
			let rope = (try? FileDocument.load(url))?.text.rope
			let matches = rope.flatMap { rope in
				rope.replacements(f.edits, encoding: encoding)?.allSatisfy {
					let text = rope.string(in: $0.0).lowercased()
					return f.expectedTexts?.contains(text) ?? (text == f.expected?.lowercased())
				}
			}
			if matches != true { return Strings.codeActions.fileChangedNamed(name: url.lastPathComponent) }
		}
		for move in edit.moves where FileManager.default.fileExists(atPath: move.to.path) {
			// A change of case finds the file itself.
			if move.from.path.lowercased() != move.to.path.lowercased() {
				return Strings.common.alreadyExists(name: move.to.lastPathComponent)
			}
		}
		var failed: [String] = []
		for f in edit.files {
			guard let url = f.url else { continue }
			do {
				try FileDocument.replace(in: url) { rope in
					guard let list = rope.replacements(f.edits, encoding: encoding) else { throw CocoaError(.fileWriteUnknown) }
					return list
				}
			} catch {
				failed.append(url.lastPathComponent)
			}
		}
		// Only when every file has its new text.
		if failed.isEmpty {
			for move in edit.moves {
				// A new namespace may need a new folder.
				try? FileManager.default.createDirectory(at: move.to.deletingLastPathComponent(), withIntermediateDirectories: true)
				guard rename(move.from.path, move.to.path) == 0 else {
					failed.append(move.from.lastPathComponent)
					continue
				}
				(NSApp.delegate as? AppDelegate)?.filesMoved(from: move.from, to: move.to)
			}
		}
		return failed.isEmpty ? nil : Strings.refactor.someFilesFailed + "\n" + failed.prefix(10).joined(separator: "\n")
	}

	static func report(_ message: String, in window: NSWindow?) {
		let alert = NSAlert()
		alert.messageText = message
		if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
	}
}

/// Quick Actions (⌥↩): fixes for the problems at the caret and refactorings of the selection
/// as a menu at the caret. Rename… (⇧F6) in a sheet with a preview of every change.
@MainActor
final class CodeActionController {
	weak var editor: EditorView?
	private let endpoint: () -> (server: LanguageServer, uri: String)?
	private var generation = 0
	private(set) var renameSheet: RenameSheet?
	/// Rename answered without a language server (PHP).
	var local: (() -> LocalRename?)?
	/// Whether the file is PHP (Extract Variable needs no server).
	var isPHP: (() -> Bool)?
	/// Formatting done without a language server (PHP).
	var formatter: (() -> LocalFormat?)?

	init(editor: EditorView, endpoint: @escaping () -> (server: LanguageServer, uri: String)?) {
		self.editor = editor
		self.endpoint = endpoint
	}

	/// Quick actions answered without a language server (PHP fixes and generated code).
	var localActions: (() -> LocalQuickActions?)?
	/// Inline Variable and Safe Delete in PHP files.
	var localInline: (() -> LocalInline?)?
	var localInlineMethod: (() -> LocalRename?)?
	var localDeletion: (() -> LocalDeletion?)?
	/// Extract Constant, Property and Parameter in PHP files.
	var localIntroduce: (() -> LocalIntroduce?)?
	/// Lists places in the Usages panel.
	var showUsages: ((String, @escaping @MainActor () async -> [NavigationTarget]?) -> Void)?
	var canShowActions: Bool { endpoint()?.server.supportsCodeActions == true || localActions?() != nil }
	var canRename: Bool { local?() != nil || endpoint()?.server.supportsRename == true }
	/// Move Class of a PHP type, answered without a language server.
	var localMove: (() -> LocalRename?)?
	var canMoveClass: Bool { isPHP?() == true && localMove?() != nil }
	/// Change Signature of a PHP function, answered without a language server.
	var localSignature: (() -> LocalRename?)?
	var canChangeSignature: Bool { isPHP?() == true && localSignature?() != nil }

	// MARK: Quick actions

	func showActions() {
		if endpoint()?.server.supportsCodeActions != true, let local = localActions?() { return showLocalActions(local) }
		guard endpoint()?.server.supportsCodeActions == true else { return NSSound.beep() }
		generation += 1
		let gen = generation
		Task { [weak self] in
			guard let found = await self?.actionsAtCaret(), let self, gen == generation else { return }
			showMenu(found.actions, at: found.offset, version: found.version)
		}
	}

	/// Code › Surround With (⌥⌘T): the statements that can go around the selected lines.
	func showSurround() {
		guard let editor else { return }
		let choices = Surround.choices(for: editor.document.language)
		guard !choices.isEmpty, editor.selections.count == 1, !editor.document.isReadOnly else { return NSSound.beep() }
		let selection = editor.selections.primary.range
		let menu = NSMenu()
		menu.autoenablesItems = false
		for choice in choices {
			menu.addItem(MenuAction(choice.title) { [weak editor] in
				guard let editor else { return }
				let (range, snippet) = choice.snippet(for: selection, in: editor.rope, indent: editor.document.format.indentUnit)
				editor.insertSnippet(snippet, replacing: range)
			})
		}
		show(menu, at: selection.lowerBound, in: editor)
	}

	private func show(_ menu: NSMenu, at offset: Int, in editor: EditorView) {
		guard let window = editor.window else { return }
		let utf16 = editor.rope.utf16Offset(ofByte: offset)
		let screen = editor.firstRect(forCharacterRange: NSRange(location: utf16, length: 0), actualRange: nil)
		let rect = editor.convert(window.convertFromScreen(screen), from: nil)
		menu.popUp(positioning: nil, at: NSPoint(x: rect.minX, y: rect.maxY), in: editor)
	}

	private func showLocalActions(_ local: @escaping LocalQuickActions) {
		guard let editor else { return }
		generation += 1
		let gen = generation, offset = editor.selections.primary.range.lowerBound, rope = editor.rope
		let version = editor.document.version
		Task { [weak self] in
			let actions = await local(offset, rope)
			guard let self, gen == generation, let editor = self.editor else { return }
			let menu = NSMenu()
			menu.autoenablesItems = false
			for (i, action) in actions.enumerated() {
				if i > 0, action.kind != actions[i - 1].kind { menu.addItem(.separator()) }
				menu.addItem(MenuAction(action.title) { [weak self] in
					guard let editor = self?.editor, editor.document.version == version else { return NSSound.beep() }
					editor.replace(action.edits.map { ($0.range, $0.text) })
				})
			}
			if actions.isEmpty {
				let item = NSMenuItem(title: Strings.codeActions.noActionsAvailable, action: nil, keyEquivalent: "")
				item.isEnabled = false
				menu.addItem(item)
			}
			show(menu, at: offset, in: editor)
		}
	}

	/// The actions for the selection and the problems it touches, nil when the text changed meanwhile.
	func actionsAtCaret() async -> (actions: [CodeAction], offset: Int, version: Int)? {
		guard let editor, let end = endpoint(), end.server.supportsCodeActions else { return nil }
		let rope = editor.rope, version = editor.document.version, encoding = end.server.positionEncoding
		let selection = editor.selections.primary.range
		// The problems at the caret or in the selection, with their ranges in the current text.
		let diagnostics: [JSONValue] = editor.document.diagnostics.compactMap { d in
			let touches = d.range.overlaps(selection) || d.range.contains(selection.lowerBound)
				|| d.range.upperBound == selection.lowerBound || (d.range.isEmpty && selection.contains(d.range.lowerBound))
			guard touches, case .object(var json) = d.data else { return nil }
			json["range"] = rope.lspRange(d.range, encoding: encoding).json
			return .object(json)
		}
		let actions: [CodeAction]
		do {
			actions = try await end.server.codeActions(uri: end.uri, range: selection, in: rope, diagnostics: diagnostics)
		} catch is CancellationError {
			return nil
		} catch {
			actions = []
		}
		guard self.editor?.document.version == version else { return nil }
		return (actions, selection.lowerBound, version)
	}

	private func showMenu(_ actions: [CodeAction], at offset: Int, version: Int) {
		guard let editor, let window = editor.window else { return }
		let menu = NSMenu()
		menu.autoenablesItems = false
		// Fixes first (the preferred one on top), then refactorings, then actions on the whole file.
		func rank(_ a: CodeAction) -> Int {
			if a.isQuickFix { return a.isPreferred ? 0 : 1 }
			return a.kind.hasPrefix("source") ? 3 : 2
		}
		let sorted = actions.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
		var last: Int?
		for action in sorted {
			let r = rank(action)
			if let last, last != r, r != 1 { menu.addItem(.separator()) }
			last = r
			let item = MenuAction(action.title) { [weak self] in self?.perform(action, version: version) }
			if let reason = action.disabledReason {
				item.isEnabled = false
				item.toolTip = reason
			}
			menu.addItem(item)
		}
		if actions.isEmpty {
			let item = NSMenuItem(title: Strings.codeActions.noActionsAvailable, action: nil, keyEquivalent: "")
			item.isEnabled = false
			menu.addItem(item)
		}
		let utf16 = editor.rope.utf16Offset(ofByte: offset)
		let screen = editor.firstRect(forCharacterRange: NSRange(location: utf16, length: 0), actualRange: nil)
		let rect = editor.convert(window.convertFromScreen(screen), from: nil)
		menu.popUp(positioning: nil, at: NSPoint(x: rect.minX, y: rect.maxY), in: editor)
	}

	func perform(_ action: CodeAction, version: Int) {
		guard let end = endpoint() else { return }
		let encoding = end.server.positionEncoding
		Task { [weak self] in
			do {
				let resolved = try await end.server.resolve(action)
				guard let self, let editor = self.editor else { return }
				if let edit = resolved.edit {
					guard editor.document.version == version else { return NSSound.beep() }
					if let problem = WorkspaceEditor.apply(edit, encoding: encoding) {
						return WorkspaceEditor.report(problem, in: editor.window)
					}
				}
				// A command's edits come back as workspace/applyEdit.
				if let command = resolved.command { try await end.server.execute(command) }
			} catch is CancellationError {
			} catch {
				WorkspaceEditor.report(Self.message(error), in: self?.editor?.window)
			}
		}
	}

	static func message(_ error: Error) -> String {
		(error as? RPCError)?.message ?? error.localizedDescription
	}

	// MARK: Formatting

	var canFormat: Bool { formatter?() != nil || endpoint()?.server.supportsFormatting ?? false }

	/// Reformat Code (⌥⌘L): the lines of the selection, or the whole file without one or when
	/// the formatter takes only whole files.
	func format() {
		guard let editor, canFormat else { return NSSound.beep() }
		let selection = editor.selections.primary
		Task { [weak self] in
			do {
				try await self?.format(range: selection.isEmpty ? nil : selection.range)
			} catch is CancellationError {
			} catch is PHPFormatting.Missing {
				// The project has a configuration for a tool that is not there.
				(self?.editor?.window?.delegate as? DocumentWindow)?.setUpPHPFormatter(nil)
			} catch {
				WorkspaceEditor.report(Self.message(error), in: self?.editor?.window)
			}
		}
	}

	/// Formats before a save, waiting only as long as saving can.
	func formatForSave() async throws {
		if let local = formatter?() { return try await format(with: local, onSave: true, timeout: 10) }
		try await format(range: nil, timeout: 2)
	}

	private func format(with local: LocalFormat, onSave: Bool, timeout: Double) async throws {
		guard let editor else { return }
		let old = editor.rope.string, version = editor.document.version
		guard let new = try await local(old, onSave, timeout), new != old else { return }
		// Not into a file changed or closed meanwhile.
		guard let editor = self.editor, editor.document.version == version,
		      editor.document.views.contains(where: { $0 === editor }) else { return }
		editor.replace(PHPFormatter.edits(from: old, to: new))
	}

	/// Formats and applies the result as one undo step, unless the text changed meanwhile.
	/// Gives up after `timeout` seconds (saving must not wait on a stuck server).
	func format(range: Range<Int>?, timeout: Double? = nil) async throws {
		if let local = formatter?() { return try await format(with: local, onSave: false, timeout: timeout ?? 60) }
		guard let editor, let end = endpoint(), end.server.supportsFormatting else { return }
		let rope = editor.rope, version = editor.document.version, settings = editor.format
		let server = end.server, uri = end.uri
		let request: @Sendable () async throws -> [(Range<Int>, String)]? = { try await server.format(uri: uri, range: range, in: rope, settings: settings) }
		let result: [(Range<Int>, String)]??
		if let timeout {
			result = try await withThrowingTaskGroup(of: [(Range<Int>, String)]??.self) { group in
				group.addTask { try await request() }
				group.addTask { try await Task.sleep(for: .seconds(timeout)); return .none }
				defer { group.cancelAll() }
				return try await group.next() ?? .none
			}
		} else {
			result = try await request()
		}
		guard case .some(let list) = result else { return } // timed out
		guard let list else { throw RPCError(code: 0, message: Strings.codeActions.formatterReturnedOverlappingChanges) }
		guard let editor = self.editor, editor.document.version == version else { return }
		editor.replace(list)
	}

	// MARK: Rename

	func moveClass() {
		guard canMoveClass, let local = localMove?() else { return NSSound.beep() }
		rename(with: local)
	}

	func changeSignature() {
		guard canChangeSignature, let local = localSignature?() else { return NSSound.beep() }
		rename(with: local)
	}

	func rename() {
		if let local = local?() { return rename(with: local) }
		guard let editor, let end = endpoint(), end.server.supportsRename, renameSheet == nil else { return NSSound.beep() }
		let rope = editor.rope, caret = editor.caret, version = editor.document.version
		generation += 1
		let gen = generation
		Task { [weak self] in
			let symbol: (range: Range<Int>, name: String)?
			do {
				symbol = try await end.server.prepareRename(uri: end.uri, offset: caret, in: rope)
			} catch is CancellationError {
				return
			} catch {
				guard let self, gen == generation else { return }
				return WorkspaceEditor.report(Self.message(error), in: self.editor?.window)
			}
			guard let self, gen == generation, let editor = self.editor, let window = editor.window,
			      editor.document.version == version else { return }
			guard let symbol else {
				return WorkspaceEditor.report(Strings.codeActions.cannotRename, in: window)
			}
			showRename(symbol.name, version: version, encoding: end.server.positionEncoding, in: window) { name in
				try await end.server.rename(uri: end.uri, offset: caret, in: rope, to: name)
			}
		}
	}

	func rename(with local: @escaping LocalRename) {
		guard let editor, renameSheet == nil else { return NSSound.beep() }
		let rope = editor.rope, caret = editor.caret, version = editor.document.version
		generation += 1
		let gen = generation
		Task { [weak self] in
			do {
				let prepared = try await local(caret, rope)
				guard let self, gen == generation, let editor = self.editor, let window = editor.window,
				      editor.document.version == version else { return }
				showRename(prepared.name, version: version, encoding: .utf16, in: window, style: prepared.style, compute: prepared.edit)
			} catch {
				guard let self, gen == generation else { return }
				WorkspaceEditor.report(Self.message(error), in: self.editor?.window)
			}
		}
	}

	private func showRename(_ name: String, version: Int, encoding: PositionEncoding, in window: NSWindow,
	                        style: RenameSheet.Style? = nil,
	                        compute: @escaping @MainActor (String) async throws -> WorkspaceEdit?) {
		let root = (window.delegate as? DocumentWindow)?.project?.url
		let sheet = RenameSheet(name: name, root: root, style: style, compute: compute)
		sheet.encoding = encoding
		sheet.onApply = { [weak self] edit in
			guard let editor = self?.editor else { return false }
			guard editor.document.version == version else {
				WorkspaceEditor.report(Strings.codeActions.fileChanged, in: editor.window)
				return false
			}
			if let problem = WorkspaceEditor.apply(edit, encoding: encoding) {
				WorkspaceEditor.report(problem, in: editor.window)
				return false
			}
			return true
		}
		sheet.onClose = { [weak self] in self?.renameSheet = nil }
		renameSheet = sheet
		sheet.begin(on: window)
	}
}
