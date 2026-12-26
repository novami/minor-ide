import AppKit

/// A change of several files that is made, taken back and made again as one.
struct WorkspaceChange {
	struct File {
		/// Before the files are renamed.
		let url: URL
		let edits: [EditReversal.Edit]
		let before: Rope
		let after: Rope
	}

	/// Stays the same when it is taken back and made again.
	var id = UUID()
	var date = Date()
	/// `Rename “show”`
	let title: String
	var files: [File]
	var moves: [WorkspaceEdit.Move]

	var size: Int { files.reduce(0) { $0 + $1.before.byteCount + $1.after.byteCount } }

	/// Where the file is once the change is made.
	func current(_ url: URL) -> URL { moves.first { $0.from.standardizedFileURL == url.standardizedFileURL }?.to ?? url }

	/// The change back. Its files have the names the change gave them.
	var reversed: WorkspaceChange {
		WorkspaceChange(id: id, date: date, title: title, files: files.map { file in
			File(url: current(file.url), edits: EditReversal.inverse(of: file.edits, before: file.before), before: file.after, after: file.before)
		}, moves: moves.reversed().map { .init(from: $0.to, to: $0.from) })
	}
}

extension WorkspaceChange {
	/// As it is kept in Local History.
	init(_ saved: ChangeHistory.Change) {
		self.init(id: saved.id, date: saved.date, title: saved.title, files: saved.files.map { file in
			File(url: URL(fileURLWithPath: file.path), edits: file.edits.map { ($0.start..<$0.end, $0.text) }, before: Rope(file.before), after: Rope(file.after))
		}, moves: saved.moves.map { .init(from: URL(fileURLWithPath: $0.from), to: URL(fileURLWithPath: $0.to)) })
	}

	func saved(isUndone: Bool) -> ChangeHistory.Change {
		.init(id: id, title: title, date: date, isUndone: isUndone, files: files.map { file in
			.init(path: file.url.standardizedFileURL.path, edits: file.edits.map { .init(start: $0.range.lowerBound, end: $0.range.upperBound, text: $0.text) },
			      before: file.before.string, after: file.after.string)
		}, moves: moves.map { .init(from: $0.from.standardizedFileURL.path, to: $0.to.standardizedFileURL.path) })
	}
}

/// Applies a `WorkspaceEdit`: open files change in their editors (one undo step each),
/// others are written at once like Replace in Files (previous versions in Local History).
/// All of it happens or nothing does. The last changes can be taken back as a whole.
@MainActor
enum WorkspaceEditor {
	private static let maxChanges = 10
	/// Bytes of the texts kept to take changes back.
	private static let maxSize = 32 << 20

	private(set) static var done: [WorkspaceChange] = []
	private(set) static var undone: [WorkspaceChange] = []
	/// While a change is being made the undo of an editor means only its own step.
	private static var isBusy = false

	/// Folders made for moved files, which go when the move is taken back.
	private static var made: Set<String> = []

	// MARK: Changes

	/// Nil when applied, else what went wrong. One with a `title` can be taken back.
	static func apply(_ edit: WorkspaceEdit, encoding: PositionEncoding, title: String? = nil) -> String? {
		if edit.hasFileOperations { return Strings.codeActions.fileOperationsUnsupported }
		// All or nothing: a file edited since the server computed the change stops it.
		for f in edit.files {
			guard let url = f.url else { return Strings.codeActions.remoteFileUnsupported }
			if let version = f.version, let doc = FileDocument.document(for: url), doc.text.version != version {
				return Strings.codeActions.fileChangedNamed(name: url.lastPathComponent)
			}
		}
		var change = WorkspaceChange(title: title ?? "", files: [], moves: edit.moves)
		for f in edit.files {
			guard let url = f.url else { continue }
			let changed = Strings.codeActions.fileChangedNamed(name: url.lastPathComponent)
			guard let rope = (try? FileDocument.load(url))?.text.rope, let list = rope.replacements(f.edits, encoding: encoding) else { return changed }
			// Without versions the text itself tells whether the places are still right.
			if f.expected != nil || f.expectedTexts != nil {
				let isRight = list.allSatisfy {
					let text = rope.string(in: $0.0).lowercased()
					return f.expectedTexts?.contains(text) ?? (text == f.expected?.lowercased())
				}
				guard isRight else { return changed }
			}
			var after = rope
			ChangeSet(list).apply(to: &after)
			change.files.append(.init(url: url, edits: list.map { ($0.0, $0.1) }, before: rope, after: after))
		}
		if let problem = perform(change) { return problem }
		if title != nil {
			undone.removeAll()
			keep(change)
			save(change, isUndone: false)
		}
		return nil
	}

	/// Takes the change back, or makes it again when it was taken back before.
	static func revert(_ change: WorkspaceChange, isRedo: Bool) -> String? {
		var back = change.reversed, changed: [String] = [], finished: [WorkspaceChange.File] = [], left: [WorkspaceChange.File] = []
		for file in back.files {
			guard let current = (try? FileDocument.load(file.url))?.text.rope else {
				changed.append(file.url.lastPathComponent)
				continue
			}
			if EditReversal.same(current, file.after) {
				// Taken back in its editor already.
				finished.append(file)
			} else if let edits = EditReversal.moved(file.edits, after: file.before, current: current) {
				var after = current
				ChangeSet(edits.map { ($0.range, $0.text) }).apply(to: &after)
				left.append(.init(url: file.url, edits: edits, before: current, after: after))
			} else {
				changed.append(file.url.lastPathComponent)
			}
		}
		back.files = left
		for move in back.moves where !FileManager.default.fileExists(atPath: move.from.path) { changed.append(move.from.lastPathComponent) }
		if !changed.isEmpty {
			return Strings.codeActions.undoRefused + "\n" + Set(changed).sorted().prefix(10).joined(separator: "\n")
		}
		if let problem = perform(back, isRevert: true) { return problem }
		for move in back.moves {
			var folder = move.from.deletingLastPathComponent().path
			// Only an empty one can be removed like this.
			while made.contains(folder), rmdir(folder) == 0 {
				made.remove(folder)
				folder = (folder as NSString).deletingLastPathComponent
			}
		}
		done.removeAll { $0.id == change.id }
		undone.removeAll { $0.id == change.id }
		// Taking this one back makes the change again.
		back.files += finished
		if isRedo { keep(back) } else { undone.append(back) }
		save(back, isUndone: !isRedo)
		return nil
	}

	/// Beside the versions of the files, also for the next launch.
	private static func save(_ change: WorkspaceChange, isUndone: Bool) {
		guard let history = FileDocument.history, change.files.count > 1 || !change.moves.isEmpty else { return }
		try? ChangeHistory(history).save(change.saved(isUndone: isUndone))
	}

	private static func keep(_ change: WorkspaceChange) {
		done.append(change)
		while done.count > maxChanges || done.count > 1 && done.reduce(0, { $0 + $1.size }) > maxSize { done.removeFirst() }
	}

	/// The last change of a project to take back, or to make again.
	static func last(in project: Project?, isRedo: Bool) -> WorkspaceChange? {
		(isRedo ? undone : done).last { change in (change.files.map(\.url) + change.moves.map(\.from)).contains { project?.contains($0) == true } }
	}

	// MARK: Files

	/// Makes the change, and when a file cannot be changed takes back what was done before it.
	private static func perform(_ change: WorkspaceChange, isRevert: Bool = false) -> String? {
		for move in change.moves where FileManager.default.fileExists(atPath: move.to.path) {
			// A change of case finds the file itself.
			if move.from.path.lowercased() != move.to.path.lowercased() {
				return Strings.common.alreadyExists(name: move.to.lastPathComponent)
			}
		}
		isBusy = true
		defer { isBusy = false }
		var written: [WorkspaceChange.File] = [], moved: [WorkspaceEdit.Move] = [], failed: [String] = []
		for file in change.files where !file.edits.isEmpty {
			do {
				try write(file, byStep: isRevert)
				written.append(file)
			} catch {
				failed.append(file.url.lastPathComponent)
				break
			}
		}
		// Only when every file has its new text.
		if failed.isEmpty {
			for move in change.moves {
				// A new namespace may need a new folder.
				var folder = move.to.deletingLastPathComponent().path
				while folder != "/", !FileManager.default.fileExists(atPath: folder) {
					made.insert(folder)
					folder = (folder as NSString).deletingLastPathComponent
				}
				try? FileManager.default.createDirectory(at: move.to.deletingLastPathComponent(), withIntermediateDirectories: true)
				guard rename(move.from.path, move.to.path) == 0 else {
					failed.append(move.from.lastPathComponent)
					break
				}
				moved.append(move)
				(NSApp.delegate as? AppDelegate)?.filesMoved(from: move.from, to: move.to)
			}
		}
		guard !failed.isEmpty else { return nil }
		for move in moved.reversed() {
			if rename(move.to.path, move.from.path) == 0 { (NSApp.delegate as? AppDelegate)?.filesMoved(from: move.to, to: move.from) } else { failed.append(move.to.lastPathComponent) }
		}
		for file in written.reversed() {
			do {
				try write(.init(url: file.url, edits: EditReversal.inverse(of: file.edits, before: file.before), before: file.after, after: file.before), byStep: true)
			} catch { failed.append(file.url.lastPathComponent) }
		}
		return Strings.refactor.someFilesFailed + "\n" + failed.prefix(10).joined(separator: "\n")
	}

	/// `byStep` looks for the text in the undo steps of the editor first, which leaves nothing behind.
	private static func write(_ file: WorkspaceChange.File, byStep: Bool) throws {
		if let doc = FileDocument.document(for: file.url), let editor = doc.text.views.first {
			guard !doc.text.isReadOnly else { throw CocoaError(.fileWriteNoPermission) }
			let steps: [(step: (Any?) -> Void, back: (Any?) -> Void)] = [(editor.undo, editor.redo), (editor.redo, editor.undo)]
			for (step, back) in byStep ? steps : [] {
				let version = doc.text.version
				step(nil)
				if EditReversal.same(doc.text.rope, file.after) { return }
				if doc.text.version != version { back(nil) }
			}
		}
		try FileDocument.replace(in: file.url) { rope in
			// Saving may have added the last line end or removed spaces at the ends of lines.
			guard let edits = EditReversal.moved(file.edits, after: file.before, current: rope) else { throw CocoaError(.fileWriteUnknown) }
			return edits.map { ($0.range, $0.text) }
		}
	}

	// MARK: Undo in an editor

	/// Whether the undo of an editor is a part of a larger change, which is then asked about.
	static func asks(for editor: EditorView, isRedo: Bool) -> Bool {
		guard !isBusy, let window = editor.window, window.attachedSheet == nil, let change = (isRedo ? undone : done).last,
		      change.files.count > 1 || !change.moves.isEmpty,
		      let doc = FileDocument.all.first(where: { $0.text === editor.document }), let url = doc.url?.standardizedFileURL,
		      let file = change.files.first(where: { change.current($0.url).standardizedFileURL == url }), EditReversal.same(editor.rope, file.after) else { return false }
		let alert = NSAlert()
		alert.messageText = title(of: change, isRedo: isRedo)
		alert.informativeText = Strings.codeActions.undoEverywhereInfo
		alert.addButton(withTitle: Strings.codeActions.undoEverywhere)
		alert.addButton(withTitle: Strings.codeActions.undoHere)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { [weak editor, weak window] response in
			MainActor.assumeIsolated {
				if response == .alertFirstButtonReturn {
					if let problem = revert(change, isRedo: isRedo) { report(problem, in: window) }
				} else if response == .alertSecondButtonReturn {
					isBusy = true
					defer { isBusy = false }
					if isRedo { editor?.redo(nil) } else { editor?.undo(nil) }
				}
			}
		}
		return true
	}

	static func title(of change: WorkspaceChange, isRedo: Bool) -> String {
		isRedo ? Strings.menu.redoRefactoring(name: change.title) : Strings.menu.undoRefactoring(name: change.title)
	}

	static func report(_ message: String, in window: NSWindow?) {
		let alert = NSAlert()
		alert.messageText = message
		if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
	}
}
