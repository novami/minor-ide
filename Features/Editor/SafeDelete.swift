import AppKit

/// Inline Variable or Method (⌥⌘N) and Safe Delete of the PHP name at the caret.
extension CodeActionController {
	var canInline: Bool { isPHP?() == true && localInline?() != nil }
	var canSafeDelete: Bool { isPHP?() == true && localDeletion?() != nil }

	func inline() {
		guard canInline, let editor, let local = localInline?() else { return NSSound.beep() }
		if !Self.isVariable(at: editor.caret, in: editor.rope), let method = localInlineMethod?() { return rename(with: method) }
		ask(local) { editor, edits, _ in editor.replace(edits.map { ($0.range, $0.text) }) }
	}

	/// Whether the word at a byte offset starts with `$`.
	static func isVariable(at offset: Int, in rope: Rope) -> Bool {
		let before = rope.bytes(in: max(0, offset - 200)..<offset)
		if before.last == UInt8(ascii: "$") { return true }
		if offset < rope.byteCount, rope.bytes(in: offset..<(offset + 1)).first == UInt8(ascii: "$") { return true }
		let word = before.reversed().prefix { $0 == 95 || $0 >= 0x80 || (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
		return before.dropLast(word.count).last == UInt8(ascii: "$")
	}

	func safeDelete() {
		guard canSafeDelete, let local = localDeletion?() else { return NSSound.beep() }
		ask(local) { [weak self] editor, found, window in
			// The Trash gets the file as saved, so unsaved changes keep it.
			let document = FileDocument.all.first { $0.text === editor.document }
			let file = found.plan.isWholeFile && document?.isEdited == false ? document?.url : nil
			// With nothing in doubt it is one undoable change of the editor.
			guard file != nil || !found.isClear else { return editor.replace([(found.plan.range, "")]) }
			self?.confirm(found, file: file, version: editor.document.version, in: window)
		}
	}

	/// Runs a search for the name at the caret and hands over its result, unless the text changed meanwhile.
	private func ask<Found>(_ search: @escaping @MainActor (Int, Rope) async throws -> Found,
	                        then use: @escaping @MainActor (EditorView, Found, NSWindow) -> Void) {
		guard let editor else { return NSSound.beep() }
		let rope = editor.rope, caret = editor.caret, version = editor.document.version
		Task { [weak self] in
			do {
				let found = try await search(caret, rope)
				guard let editor = self?.editor, let window = editor.window, editor.document.version == version,
				      window.attachedSheet == nil else { return }
				use(editor, found, window)
			} catch {
				guard let window = self?.editor?.window, window.attachedSheet == nil else { return }
				WorkspaceEditor.report((error as? RPCError)?.message ?? error.localizedDescription, in: window)
			}
		}
	}

	private func confirm(_ found: PreparedDeletion, file: URL?, version: Int, in window: NSWindow) {
		let alert = found.alert(file: file)
		let places = found.usages + found.possible
		alert.beginSheetModal(for: window) { [weak self] response in
			MainActor.assumeIsolated {
				guard let self, let editor = self.editor else { return }
				let first = NSApplication.ModalResponse.alertFirstButtonReturn
				if !places.isEmpty, response == first {
					self.showUsages?(found.plan.name) { places }
				} else if response == (places.isEmpty ? first : .alertSecondButtonReturn) {
					guard editor.document.version == version else {
						return WorkspaceEditor.report(Strings.codeActions.fileChanged, in: window)
					}
					guard let file else { return editor.replace([(found.plan.range, "")]) }
					do {
						try FileManager.default.trashItem(at: file, resultingItemURL: nil)
					} catch {
						WorkspaceEditor.report(error.localizedDescription, in: window)
					}
				}
			}
		}
	}
}

extension PreparedDeletion {
	/// Nothing uses the declaration, as far as the search can tell.
	var isClear: Bool { usages.isEmpty && possible.isEmpty && !plan.isImplicit }

	/// The question before deleting. With places to look at, looking is the default.
	func alert(file: URL?) -> NSAlert {
		let alert = NSAlert()
		alert.messageText = Strings.refactor.safeDeleteTitle(name: plan.name)
		var lines: [String] = []
		if !usages.isEmpty { lines.append(Strings.refactor.safeDeleteUsages(count: usages.count)) }
		if !possible.isEmpty { lines.append(Strings.refactor.safeDeletePossible(count: possible.count)) }
		if plan.isImplicit { lines.append(Strings.refactor.safeDeleteImplicit) }
		lines.append(Strings.refactor.safeDeleteRunTime)
		if let file { lines.append(Strings.refactor.safeDeleteFile(name: file.lastPathComponent)) }
		alert.informativeText = lines.joined(separator: "\n\n")
		let hasPlaces = !(usages + possible).isEmpty
		if hasPlaces { alert.addButton(withTitle: Strings.refactor.safeDeleteShow) }
		alert.addButton(withTitle: isClear ? Strings.refactor.safeDeleteButton : Strings.refactor.safeDeleteAnyway).hasDestructiveAction = true
		alert.addButton(withTitle: Strings.common.cancel).keyEquivalent = "\u{1b}"
		return alert
	}
}
