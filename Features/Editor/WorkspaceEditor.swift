import AppKit

/// A change of several files that is made, taken back and made again as one or by its files.
struct WorkspaceChange {
	struct File {
		let url: URL
		/// Its new name, when it gets one.
		var movedTo: URL?
		var edits: [EditReversal.Edit] = []
		var before = Rope("")
		var after = Rope("")
		/// Its path when the change was made first.
		var origin: String
		var folder: ChangeHistory.File.Folder?

		/// Where the file is once the change is made.
		var current: URL { movedTo ?? url }

		/// The way back. The file has the name the change gave it.
		var reversed: File {
			File(url: current, movedTo: movedTo == nil ? nil : url, edits: EditReversal.inverse(of: edits, before: before), before: after, after: before, origin: origin, folder: folder)
		}

		init(url: URL, movedTo: URL? = nil, edits: [EditReversal.Edit] = [], before: Rope = Rope(""), after: Rope = Rope(""), origin: String? = nil, folder: ChangeHistory.File.Folder? = nil) {
			(self.url, self.movedTo, self.edits, self.before, self.after) = (url, movedTo, edits, before, after)
			self.origin = origin ?? url.stablePath
			self.folder = folder
		}

		/// As it is kept in Local History.
		init(_ saved: ChangeHistory.File) {
			self.init(url: URL(fileURLWithPath: saved.path), movedTo: saved.movedTo.map { URL(fileURLWithPath: $0) }, edits: saved.edits.map { ($0.start..<$0.end, $0.text) },
			          before: Rope(saved.before), after: Rope(saved.after), origin: saved.origin, folder: saved.folder)
		}

		func saved(isUndone: Bool) -> ChangeHistory.File {
			.init(origin: origin, path: url.stablePath, movedTo: movedTo?.stablePath, edits: edits.map { .init(start: $0.range.lowerBound, end: $0.range.upperBound, text: $0.text) },
			      before: before.string, after: after.string, isUndone: isUndone, folder: folder)
		}
	}

	/// Stays the same when it is taken back and made again.
	var id = UUID()
	var date = Date()
	/// `Rename “show”`
	let title: String
	var files: [File]

	var size: Int { files.reduce(0) { $0 + $1.before.byteCount + $1.after.byteCount } }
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
	/// What the user asked a language server for, while it answers with its changes.
	static var command: String?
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
		var change = WorkspaceChange(title: title ?? "", files: [])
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
			change.files.append(.init(url: url, movedTo: edit.moved(url), edits: list.map { ($0.0, $0.1) }, before: rope, after: after, folder: edit.isCarried(url) ? .inside : nil))
		}
		for move in edit.moves where !change.files.contains(where: { $0.url.stablePath == move.from.stablePath }) {
			change.files.append(.init(url: move.from, movedTo: move.to, folder: move.from.isFolder ? .itself : edit.isCarried(move.from) ? .inside : nil))
		}
		return title == nil ? perform(change.files) : apply(change)
	}

	/// The same for a change with everything worked out, which is kept to be taken back.
	static func apply(_ change: WorkspaceChange) -> String? {
		if let problem = perform(change.files) { return problem }
		undone.removeAll()
		done.append(change)
		trim()
		save(change, change.files, isUndone: false)
		return nil
	}

	/// Takes the change back, or makes it again when it was taken back before. All of its `files`, or only those given.
	static func revert(_ change: WorkspaceChange, isRedo: Bool) -> String? {
		var changed: [String] = [], finished: [WorkspaceChange.File] = [], left: [WorkspaceChange.File] = []
		for file in change.files.map(\.reversed) {
			if file.movedTo != nil, !FileManager.default.fileExists(atPath: file.url.path) {
				changed.append(file.url.lastPathComponent)
				continue
			}
			if file.edits.isEmpty {
				left.append(file)
				continue
			}
			guard let current = (try? FileDocument.load(file.url))?.text.rope else {
				changed.append(file.url.lastPathComponent)
				continue
			}
			if EditReversal.same(current, file.after), file.movedTo == nil {
				// Taken back in its editor already.
				finished.append(file)
			} else if EditReversal.same(current, file.after) {
				left.append(.init(url: file.url, movedTo: file.movedTo, before: current, after: current, origin: file.origin, folder: file.folder))
			} else if let edits = EditReversal.moved(file.edits, after: file.before, current: current) {
				var after = current
				ChangeSet(edits.map { ($0.range, $0.text) }).apply(to: &after)
				left.append(.init(url: file.url, movedTo: file.movedTo, edits: edits, before: current, after: after, origin: file.origin, folder: file.folder))
			} else {
				changed.append(file.url.lastPathComponent)
			}
		}
		if !changed.isEmpty {
			return Strings.codeActions.undoRefused + "\n" + Set(changed).sorted().prefix(10).joined(separator: "\n")
		}
		if let problem = perform(left, isRevert: true) { return problem }
		for file in left where file.movedTo != nil && file.folder != .inside {
			var folder = file.url.deletingLastPathComponent().path
			// Only an empty one can be removed like this.
			while made.contains(folder), rmdir(folder) == 0 {
				made.remove(folder)
				folder = (folder as NSString).deletingLastPathComponent
			}
		}
		// These files go from one list to the other, the rest of the change stays where it is.
		let back = left + finished, origins = Set(back.map(\.origin))
		func take(_ list: inout [WorkspaceChange]) {
			guard let at = list.firstIndex(where: { $0.id == change.id }) else { return }
			list[at].files.removeAll { origins.contains($0.origin) }
			if list[at].files.isEmpty { list.remove(at: at) }
		}
		func give(_ list: inout [WorkspaceChange]) {
			var whole = WorkspaceChange(id: change.id, date: change.date, title: change.title, files: back)
			if let at = list.firstIndex(where: { $0.id == change.id }) { whole.files += list.remove(at: at).files }
			list.append(whole)
		}
		if isRedo {
			take(&undone)
			give(&done)
			trim()
		} else {
			take(&done)
			give(&undone)
		}
		save(change, back, isUndone: !isRedo)
		return nil
	}

	/// Beside the versions of the files, also for the next launch.
	private static func save(_ change: WorkspaceChange, _ files: [WorkspaceChange.File], isUndone: Bool) {
		guard let history = FileDocument.history.map(ChangeHistory.init) else { return }
		let new = files.map { $0.saved(isUndone: isUndone) }, origins = Set(files.map(\.origin))
		let kept = history.change(change.id)?.files ?? []
		// In the order they were changed first.
		var all = kept.map { old in origins.contains(old.origin) ? new.first { $0.origin == old.origin } ?? old : old }
		all += new.filter { file in !kept.contains { $0.origin == file.origin } }
		guard all.count > 1 || all.contains(where: { $0.movedTo != nil }) else { return }
		try? history.save(.init(id: change.id, title: change.title, date: change.date, files: all))
	}

	private static func trim() {
		while done.count > maxChanges || done.count > 1 && done.reduce(0, { $0 + $1.size }) > maxSize { done.removeFirst() }
	}

	/// The last change of a project to take back, or to make again.
	static func last(in project: Project?, isRedo: Bool) -> WorkspaceChange? {
		(isRedo ? undone : done).last { change in change.files.contains { project?.contains($0.url) == true } }
	}

	// MARK: Files

	/// The moves one after another. A folder goes with all that is in it, then what gets another name there.
	private static func steps(_ files: [WorkspaceChange.File]) -> [WorkspaceEdit.Move] {
		var folders: [(from: String, to: String)] = [], steps: [WorkspaceEdit.Move] = []
		for file in files.sorted(by: { ($0.folder == .itself ? 0 : 1, $0.url.pathComponents.count) < ($1.folder == .itself ? 0 : 1, $1.url.pathComponents.count) }) {
			guard let target = file.movedTo else { continue }
			var from = file.url.stablePath
			for folder in folders { from = PathMove.moved(from, from: folder.from, to: folder.to) }
			if from == target.stablePath { continue }
			if file.folder == .itself { folders.append((from, target.stablePath)) }
			steps.append(.init(from: URL(fileURLWithPath: from), to: target))
		}
		return steps
	}

	/// Makes the change, and when a file cannot be changed takes back what was done before it.
	private static func perform(_ files: [WorkspaceChange.File], isRevert: Bool = false) -> String? {
		let moves = steps(files)
		/// A change of case finds the file itself.
		func isTaken(_ move: WorkspaceEdit.Move) -> Bool { FileManager.default.fileExists(atPath: move.to.path) && move.from.path.lowercased() != move.to.path.lowercased() }
		if let taken = moves.first(where: isTaken) { return Strings.common.alreadyExists(name: taken.to.lastPathComponent) }
		isBusy = true
		defer { isBusy = false }
		var written: [WorkspaceChange.File] = [], moved: [WorkspaceEdit.Move] = [], failed: [String] = []
		for file in files where !file.edits.isEmpty {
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
			for move in moves {
				// A new namespace may need a new folder.
				var folder = move.to.deletingLastPathComponent().path
				while folder != "/", !FileManager.default.fileExists(atPath: folder) {
					made.insert(folder)
					folder = (folder as NSString).deletingLastPathComponent
				}
				try? FileManager.default.createDirectory(at: move.to.deletingLastPathComponent(), withIntermediateDirectories: true)
				// A folder may have brought a file of that name.
				guard !isTaken(move), rename(move.from.path, move.to.path) == 0 else {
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
				try write(.init(url: file.url, edits: EditReversal.inverse(of: file.edits, before: file.before), before: file.after, after: file.before, origin: file.origin), byStep: true)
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
		      change.files.count > 1 || change.files.contains(where: { $0.movedTo != nil }),
		      let doc = FileDocument.all.first(where: { $0.text === editor.document }), let path = doc.url?.stablePath,
		      let file = change.files.first(where: { $0.current.stablePath == path }), EditReversal.same(editor.rope, file.after) else { return false }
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
