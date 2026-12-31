import AppKit

/// What changed in a file: the preview beside the list or in a window, comparison and conflicts.
extension GitPanel: NSWindowDelegate {
	/// The text of a file for the conflict window, nil for a missing, binary or huge one.
	private func conflictText(_ url: URL) -> String? {
		if let open = FileDocument.document(for: url) { return open.text.rope.string }
		guard let data = BoundedRead.data(url, limit: 8 << 20), !data.prefix(8000).contains(0) else { return nil }
		return (try? FileDocument.load(url))?.text.rope.string
	}

	/// Two columns of choices with the result between them, or the whole file from one side
	/// when it has no markers to work with (binary, deleted by one side).
	func resolveConflict(_ change: GitChange) {
		guard project.isTrusted, !busy, let root, change.kind == .conflicted, save([change]) else { return }
		let url = root.appendingPathComponent(change.path), path = change.path
		guard let text = conflictText(url), let segments = MergeConflicts.parse(text.components(separatedBy: "\n")),
		      segments.contains(where: { if case .conflict = $0 { true } else { false } }) else {
			let alert = NSAlert()
			alert.messageText = Strings.conflict.cannotSplit
			alert.informativeText = Strings.conflict.cannotSplitDetail
			alert.addButton(withTitle: Strings.conflict.keepOurs)
			alert.addButton(withTitle: Strings.conflict.keepTheirs)
			alert.addButton(withTitle: Strings.common.cancel)
			switch alert.runModal() {
			case .alertFirstButtonReturn: perform { $0.resolve(path, keeping: .ours, in: $1) }
			case .alertSecondButtonReturn: perform { $0.resolve(path, keeping: .theirs, in: $1) }
			default: break
			}
			return
		}
		let name = (path as NSString).lastPathComponent
		let conflict = ConflictWindow(name: name, segments: segments) { [weak self] result in
			guard let self else { return false }
			// The file must still be the one the choices were made on.
			guard self.conflictText(url) == text else {
				let alert = NSAlert()
				alert.messageText = Strings.conflict.changedMeanwhile
				alert.runModal()
				return false
			}
			do {
				try FileDocument.replace(in: url) { [(0..<$0.byteCount, result)] }
				if let open = FileDocument.document(for: url), !open.autoSave() { throw CocoaError(.fileWriteUnknown) }
			} catch {
				NSSound.beep()
				return false
			}
			self.perform { $0.stage([path], in: $1) }
			return true
		}
		conflict.onClose = { [weak self, weak conflict] in self?.conflictWindows.removeAll { $0 === conflict } }
		conflictWindows.append(conflict)
	}

	func showDiff() {
		let nodes = table.selectedRowIndexes.compactMap { table.item(atRow: $0) as? GitNode }
		nodes.compactMap(\.change).first.map(showDiff)
	}

	/// HEAD against the file in the editor or on disk, nil for a binary or huge file.
	private func diffTexts(_ change: GitChange) async -> (before: String, after: String)? {
		guard project.isTrusted, let root, !change.path.hasSuffix("/"), !change.isSubmodule else { return nil }
		let file = root.appendingPathComponent(change.path)
		let editor = change.kind == .deleted ? nil : FileDocument.document(for: file)?.text.rope.string
		guard let git = await ToolsModel.shared.gitTool(), project.isTrusted else { return nil }
		let (old, new) = await Task.detached(priority: .userInitiated) {
			(git.headContents(path: change.original ?? change.path, in: root), try? Data(contentsOf: file))
		}.value
		let limit = 8 << 20
		func text(_ data: Data?) -> String? {
			guard let data else { return "" }
			guard data.count <= limit, !data.prefix(8000).contains(0) else { return nil }
			return TextFile.load(data).text
		}
		guard let before = text(old), let after = editor ?? text(new) else { return nil }
		return (LineChanges.lines(before).joined(separator: "\n"), LineChanges.lines(after).joined(separator: "\n"))
	}

	func showDiff(_ change: GitChange) {
		guard project.isTrusted, let root, !change.path.hasSuffix("/"), !change.isSubmodule else { return }
		let file = root.appendingPathComponent(change.path)
		Task {
			guard let texts = await diffTexts(change) else { return show(Strings.git.noDiff, detail: "") }
			let compare = CompareWindow(title: file.lastPathComponent, old: texts.before, new: texts.after,
			                            oldLabel: Strings.git.committed, newLabel: Strings.git.working)
			compare.onClose = { [weak owner = self, weak compare] in owner?.compareWindows.removeAll { $0 === compare } }
			compareWindows.append(compare)
		}
	}

	/// The one selected file, next to the list.
	func showPreview() {
		diffToken += 1
		let token = diffToken
		let changes = selectedChanges
		var change = changes.count == 1 ? changes[0] : nil
		// Typing may undo the whole change: the file stays open while it is being edited.
		if changes.isEmpty, project.isTrusted, preview?.isEditing == true { change = preview?.change }
		guard let change, project.isTrusted, let root, !change.path.hasSuffix("/"), !change.isSubmodule else {
			return closePreview(note: changes.isEmpty && !state.changes.isEmpty && previewWindow == nil ? Strings.git.noFileChosen : "")
		}
		Task { [self] in
			guard let git = await ToolsModel.shared.gitTool(), project.isTrusted else { return }
			let stage = await Task.detached(priority: .userInitiated) { git.partialStage(of: change, in: root) }.value
			guard token == diffToken, project.isTrusted else { return }
			guard let stage else { return closePreview(note: Strings.git.noDiff) }
			let shown: CommitDiffView
			if let preview, preview.change.path == change.path, preview.change.kind == change.kind || preview.isEditing {
				shown = preview
			} else {
				shown = openPreview(change, file: root.appendingPathComponent(change.path))
			}
			shown.onToggle = { [weak self] region in
				guard let self, save([change]) else { return }
				perform { $0.toggle(region, of: change, in: $1) }
			}
			shown.onChoose = { [weak self] lines, region in
				guard let self, save([change]) else { return }
				perform { $0.choose(lines, of: region, of: change, in: $1) }
			}
			shown.show(stage, selectable: change.kind != .conflicted && !busy)
		}
	}

	private func openPreview(_ change: GitChange, file: URL) -> CommitDiffView {
		closePreview(note: "")
		let made = CommitDiffView(change: change, file: file)
		made.onSaved = { [weak self] in
			self?.showPreview()
			self?.filesChanged()
		}
		made.onPopOut = previewWindow == nil ? { [weak self] in self?.popOutPreview() } : nil
		place(made, in: previewWindow == nil ? previewArea : windowArea)
		previewWindow?.title = file.lastPathComponent
		preview = made
		return made
	}

	private func place(_ made: CommitDiffView, in area: NSView) {
		made.removeFromSuperview()
		made.translatesAutoresizingMaskIntoConstraints = false
		area.addSubview(made)
		NSLayoutConstraint.activate([
			made.topAnchor.constraint(equalTo: area.topAnchor),
			made.leadingAnchor.constraint(equalTo: area.leadingAnchor),
			made.trailingAnchor.constraint(equalTo: area.trailingAnchor),
			made.bottomAnchor.constraint(equalTo: area.bottomAnchor),
		])
	}

	/// The preview of the chosen file in a window of its own, which follows the choice in the list.
	private func popOutPreview() {
		guard let preview, previewWindow == nil else { return }
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
		                      styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
		window.isReleasedWhenClosed = false
		window.minSize = NSSize(width: 600, height: 300)
		window.title = preview.change.path.split(separator: "/").last.map(String.init) ?? preview.change.path
		windowArea.translatesAutoresizingMaskIntoConstraints = true
		windowArea.autoresizingMask = [.width, .height]
		let content = NSView()
		window.contentView = content
		windowArea.frame = content.bounds.insetBy(dx: 8, dy: 8)
		content.addSubview(windowArea)
		window.delegate = self
		previewWindow = window
		place(preview, in: windowArea)
		preview.onPopOut = nil
		previewNote.stringValue = Strings.git.inWindow
		window.center()
		window.makeKeyAndOrderFront(nil)
	}

	func closePreview(note: String) {
		previewNote.stringValue = note.isEmpty && previewWindow != nil ? Strings.git.inWindow : note
		unsaved.removeAll { !$0.isEdited }
		if let preview, !preview.close(), let document = preview.document { unsaved.append(document) }
		preview = nil
	}

	/// The preview goes back beside the list.
	func windowWillClose(_ notification: Notification) {
		guard let window = notification.object as? NSWindow, window === previewWindow else { return }
		previewWindow = nil
		window.delegate = nil
		if let preview {
			place(preview, in: previewArea)
			preview.onPopOut = { [weak self] in self?.popOutPreview() }
		}
		previewNote.stringValue = ""
	}
}
