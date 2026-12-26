import AppKit

/// Right-click menu of the file tree: create, rename, trash, reveal, copy paths.
extension ProjectSidebar: NSMenuDelegate {
	func installMenu() {
		let menu = NSMenu()
		menu.delegate = self
		outline.menu = menu
	}

	/// The clicked node, or the project root for a click below the rows.
	private var clickedNode: FileNode {
		(outline.clickedRow >= 0 ? outline.item(atRow: outline.clickedRow) as? FileNode : nil) ?? project.root
	}

	func menuNeedsUpdate(_ menu: NSMenu) {
		menu.removeAllItems()
		let node = clickedNode
		func add(_ title: String, _ action: Selector) {
			let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
			item.target = self
			item.representedObject = node
			menu.addItem(item)
		}
		if !node.isDirectory {
			add(Strings.sidebar.openInSplitEditor, #selector(openInSplit(_:)))
			menu.addItem(.separator())
		}
		add(Strings.welcome.newFile.withEllipsis, #selector(newFile(_:)))
		add(Strings.sidebar.newFolder, #selector(newFolder(_:)))
		if node !== project.root {
			menu.addItem(.separator())
			add(Strings.codeActions.rename.withEllipsis, #selector(rename(_:)))
			add(Strings.sidebar.move.withEllipsis, #selector(move(_:)))
			add(Strings.sidebar.moveToTrash, #selector(moveToTrash(_:)))
		}
		if !project.fileKinds.untracked(at: node.url).isEmpty {
			menu.addItem(.separator())
			add(Strings.git.addToGit, #selector(addToGit(_:)))
		}
		if node.isDirectory {
			menu.addItem(.separator())
			add(Strings.sidebar.findInFolder, #selector(findInFolder(_:)))
			// The choice is kept in the project, which is not read in Restricted Mode.
			if project.isTrusted, let path = project.paths.relative(node.url.path), !path.isEmpty {
				let isSearched = project.paths.scope.reach(of: path, isDirectory: true).isSearched
				if isSearched {
					add(Strings.sidebar.excludeFromSearch, #selector(excludeFromSearch(_:)))
				} else {
					add(Strings.sidebar.includeInSearch, #selector(includeInSearch(_:)))
				}
			}
		}
		if FileDocument.history != nil {
			menu.addItem(.separator())
			add(Strings.menu.localHistory.withEllipsis, #selector(showLocalHistory(_:)))
		}
		menu.addItem(.separator())
		add(Strings.common.showInFinder, #selector(showInFinder(_:)))
		add(Strings.sidebar.copyPath, #selector(copyPath(_:)))
		add(Strings.sidebar.copyRelativePath, #selector(copyRelativePath(_:)))
		MenuIcons.apply(to: menu)
	}

	/// `git add` of a new file, or of all new files in a folder. Changes of other files stay out.
	@objc private func addToGit(_ sender: Any?) {
		guard let node = node(sender) else { return }
		let paths = project.fileKinds.untracked(at: node.url), folder = project.url
		guard !paths.isEmpty else { return }
		// Git reads the files from disk.
		for path in paths {
			let url = folder.appendingPathComponent(path)
			guard let doc = FileDocument.document(for: url), doc.isEdited, !doc.autoSave() else { continue }
			return fail(Strings.run.saveFirst(name: url.lastPathComponent))
		}
		Task {
			guard let git = await ToolsModel.shared.gitTool(), project.isTrusted else { return }
			let result = await Task.detached(priority: .userInitiated) { () -> Result<Data, GitFailure> in
				guard let root = git.repositoryRoot(of: folder), GitPanel.isInside(root, folder) else { return .failure(GitFailure(message: "")) }
				// A command line has a limited length.
				var rest = paths[...]
				while !rest.isEmpty {
					let result = git.stage(Array(rest.prefix(500)), in: root)
					if case .failure = result { return result }
					rest = rest.dropFirst(500)
				}
				return .success(Data())
			}.value
			if case .failure(let failure) = result { fail(Strings.git.failed, detail: failure.message) }
			project.fileKinds.refresh()
		}
	}

	/// A version is restored in the editor, so a file opens first.
	@objc private func showLocalHistory(_ sender: Any?) {
		guard let node = node(sender) else { return }
		if node.isDirectory { (window?.delegate as? DocumentWindow)?.showHistory(ofFolder: node.url) } else { onShowHistory?(node.url) }
	}

	@objc private func findInFolder(_ sender: Any?) {
		guard let node = node(sender) else { return }
		let rel = project.paths.relative(node.url.standardizedFileURL.path) ?? ""
		(window?.delegate as? DocumentWindow)?.findInProject(folder: rel)
	}

	private static let exclusionKnownKey = "searchExclusionKnown"

	/// What an exclusion brings has to be acknowledged once, before the first one.
	@objc private func excludeFromSearch(_ sender: Any?) {
		guard !UserDefaults.standard.bool(forKey: Self.exclusionKnownKey), let window else { return setSearched(false, sender) }
		Self.exclusionNotice().beginSheetModal(for: window) { response in
			MainActor.assumeIsolated {
				guard response == .alertFirstButtonReturn else { return }
				UserDefaults.standard.set(true, forKey: Self.exclusionKnownKey)
				self.setSearched(false, sender)
			}
		}
	}

	static func exclusionNotice() -> NSAlert {
		let alert = NSAlert()
		alert.messageText = Strings.sidebar.exclusionTitle
		alert.informativeText = [Strings.sidebar.exclusionUsages, Strings.sidebar.exclusionProblems, Strings.sidebar.exclusionRename]
			.joined(separator: "\n\n")
		alert.addButton(withTitle: Strings.sidebar.exclusionAccept)
		alert.addButton(withTitle: Strings.common.cancel)
		return alert
	}

	@objc private func includeInSearch(_ sender: Any?) { setSearched(true, sender) }

	private func setSearched(_ searched: Bool, _ sender: Any?) {
		guard let node = node(sender), let path = project.paths.relative(node.url.path) else { return }
		do {
			try project.setSearched(searched, folder: path)
		} catch {
			fail(error.localizedDescription)
		}
	}

	private func node(_ sender: Any?) -> FileNode? { (sender as? NSMenuItem)?.representedObject as? FileNode }

	/// Folder new items go into: the node itself or its parent.
	private func folder(of node: FileNode) -> FileNode { node.isDirectory ? node : (node.parent ?? project.root) }

	/// Asks for a name in a sheet. `done` gets a valid, unused name.
	private func askName(_ message: String, initial: String, in folder: URL, done: @escaping (String) -> Void) {
		let alert = NSAlert()
		alert.messageText = message
		let field = NSTextField(string: initial)
		field.frame = NSRect(x: 0, y: 0, width: 360, height: 24)
		alert.accessoryView = field
		alert.addButton(withTitle: Strings.common.ok)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = field
		guard let window = self.window else { return }
		alert.beginSheetModal(for: window) { response in
			MainActor.assumeIsolated {
				guard response == .alertFirstButtonReturn else { return }
				let name = field.stringValue.trimmingCharacters(in: .whitespaces)
				if name.isEmpty || name.contains("/") || name == "." || name == ".." {
					return self.fail(Strings.sidebar.invalidFileName(name: name))
				}
				if name != initial, FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) {
					return self.fail(Strings.common.alreadyExists(name: name))
				}
				done(name)
			}
		}
	}

	private func fail(_ message: String, detail: String = "") {
		let alert = NSAlert()
		alert.messageText = message
		alert.informativeText = detail
		if let window { alert.beginSheetModal(for: window) }
	}

	private func refresh(_ folder: FileNode) {
		if folder.reload() { outline.reloadItem(folder, reloadChildren: true) }
		outline.expandItem(folder)
	}

	@objc private func newFile(_ sender: Any?) {
		guard let node = node(sender) else { return }
		let folder = folder(of: node)
		askName(Strings.sidebar.newFileName.label, initial: "", in: folder.url) { name in
			let url = folder.url.appendingPathComponent(name)
			guard FileManager.default.createFile(atPath: url.path, contents: Data()) else { return self.fail(Strings.sidebar.fileNotCreated) }
			self.refresh(folder)
			self.onOpen?(url)
		}
	}

	@objc private func newFolder(_ sender: Any?) {
		guard let node = node(sender) else { return }
		let folder = folder(of: node)
		askName(Strings.sidebar.newFolderName.label, initial: "", in: folder.url) { name in
			do {
				try FileManager.default.createDirectory(at: folder.url.appendingPathComponent(name), withIntermediateDirectories: false)
				self.refresh(folder)
			} catch {
				self.fail(error.localizedDescription)
			}
		}
	}

	@objc private func rename(_ sender: Any?) {
		guard let node = node(sender), let parent = node.parent else { return }
		if let rename = project.latteRename(of: node.url) ?? project.pathMove(of: node.url) { self.rename(in: parent, with: rename) }
	}

	@objc private func move(_ sender: Any?) {
		guard let node = node(sender), let path = project.paths.relative(node.url.path) else { return }
		move(node, to: path)
	}

	/// Asks for the new path, `target` is offered first.
	private func move(_ node: FileNode, to target: String) {
		if let parent = node.parent, let move = project.pathMove(of: node.url, to: target) { rename(in: parent, with: move) }
	}

	// MARK: Dragging

	private func dragged(_ info: any NSDraggingInfo) -> FileNode? {
		guard info.draggingSource as? NSOutlineView === outline, let url = NSURL(from: info.draggingPasteboard) as URL? else { return nil }
		return project.root.loadedNode(for: url)
	}

	/// A dropped file or folder is not moved at once: the sheet shows what changes with it.
	func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
		guard let node = item as? FileNode, node !== project.root else { return nil }
		return node.url as NSURL
	}

	func outlineView(_ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
		guard let node = dragged(info), let over = item as? FileNode, let folder = over.isDirectory ? over : over.parent, Self.canMove(node, into: folder) else { return [] }
		outlineView.setDropItem(folder, dropChildIndex: NSOutlineViewDropOnItemIndex)
		return .move
	}

	func outlineView(_ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
		guard let node = dragged(info), let folder = item as? FileNode, Self.canMove(node, into: folder), let path = project.paths.relative(folder.url.path) else { return false }
		move(node, to: path.isEmpty ? node.name : path + "/" + node.name)
		return true
	}

	static func canMove(_ node: FileNode, into folder: FileNode) -> Bool {
		folder.isDirectory && node.parent !== folder && !PathMove.isInside(folder.url.path, node.url.path)
	}

#if DEBUG
	/// The command of the menu for a template.
	func renameForSnapshot(_ url: URL) {
		let action = ProcessInfo.processInfo.environment["MINORIDE_ACTION"], url = action == "folder" ? url.deletingLastPathComponent() : url
		let target = action == "path" || action == "folder" ? project.paths.relative(url.standardizedFileURL.path) : nil
		if let target { return project.pathMove(of: url, to: target).map { self.rename(in: project.root, with: $0) } ?? () }
		if let rename = project.latteRename(of: url) ?? project.pathMove(of: url) { self.rename(in: project.root, with: rename) }
	}
#endif

	/// A file or folder, with the places that name it.
	private func rename(in parent: FileNode, with rename: @escaping LocalRename) {
		guard renameSheet == nil else { return NSSound.beep() }
		Task { [weak self] in
			do {
				let prepared = try await rename(0, Rope(bytes: []))
				guard let self, let window, renameSheet == nil else { return }
				let sheet = RenameSheet(name: prepared.name, root: project.url, style: prepared.style, compute: prepared.edit)
				sheet.onApply = { [weak self, title = sheet.title] edit in
					if let problem = WorkspaceEditor.apply(edit, encoding: .utf16, title: title) {
						WorkspaceEditor.report(problem, in: self?.window)
						return false
					}
					guard let self else { return true }
					refresh(parent)
					// The folder it is in now.
					if let to = edit.moves.first?.to.deletingLastPathComponent(), let folder = project.root.loadedNode(for: to), folder !== parent { refresh(folder) }
					return true
				}
				sheet.onClose = { [weak self] in self?.renameSheet = nil }
				renameSheet = sheet
				sheet.begin(on: window)
			} catch {
				self?.fail((error as? RPCError)?.message ?? error.localizedDescription)
			}
		}
	}

	@objc private func moveToTrash(_ sender: Any?) {
		guard let node = node(sender), let parent = node.parent else { return }
		do {
			try FileManager.default.trashItem(at: node.url, resultingItemURL: nil) // recoverable from the Trash
			refresh(parent)
		} catch {
			fail(error.localizedDescription)
		}
	}

	@objc private func openInSplit(_ sender: Any?) {
		guard let node = node(sender) else { return }
		onOpenInSplit?(node.url)
	}

	@objc private func showInFinder(_ sender: Any?) {
		guard let node = node(sender) else { return }
		NSWorkspace.shared.activateFileViewerSelecting([node.url])
	}

	@objc private func copyPath(_ sender: Any?) {
		guard let node = node(sender) else { return }
		copy(node.url.path)
	}

	@objc private func copyRelativePath(_ sender: Any?) {
		guard let node = node(sender) else { return }
		let root = project.url.path
		copy(node.url.path == root ? "." : String(node.url.path.dropFirst(root.count + 1)))
	}

	private func copy(_ text: String) {
		NSPasteboard.general.clearContents()
		NSPasteboard.general.setString(text, forType: .string)
	}
}
