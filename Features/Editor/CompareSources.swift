import AppKit

/// Compare With File… and Compare With Branch…: the editor's text against another file or
/// the same file in a branch, in a side-by-side window.
@MainActor
enum CompareSources {
	/// Puts a reverted text into the editor, only while it is still the text the window shows.
	static func editorRevert(_ doc: FileDocument) -> (String, String) -> Bool {
		{ [weak doc] shown, result in
			guard let doc, doc.text.rope.string == shown else { return false }
			doc.replaceText(result)
			return true
		}
	}

	/// Text of a file, nil for a binary or huge one.
	nonisolated static func text(_ data: Data?, charset: Charset) -> String? {
		guard let data, data.count <= 8 << 20, !data.prefix(8000).contains(0) else { return nil }
		return TextFile.load(data, fallback: charset).text
	}

	static func compare(_ doc: FileDocument, withFile other: URL) -> CompareWindow? {
		guard let url = doc.url, let old = text(BoundedRead.data(other, limit: 8 << 20), charset: doc.format.charset) else {
			NSSound.beep()
			return nil
		}
		return CompareWindow(title: url.lastPathComponent, old: old, new: doc.text.rope.string,
		                     oldLabel: other.path(percentEncoded: false), newLabel: Strings.common.inEditor(name: url.lastPathComponent),
		                     onRevert: editorRevert(doc))
	}

	/// Asks for a branch of the file's repository, then compares with the file in it.
	static func compare(_ doc: FileDocument, withBranchIn window: NSWindow?, show: @escaping (CompareWindow) -> Void) {
		guard let url = doc.url else { return }
		Task {
			guard let git = await ToolsModel.shared.gitTool() else { return }
			let found = await Task.detached(priority: .userInitiated) { () -> (URL, String, GitBranches)? in
				guard let root = git.repositoryRoot(of: url.deletingLastPathComponent()),
				      let path = GitHistoryWindow.repositoryPath(of: url, root: root) else { return nil }
				return (root, path, git.branches(in: root))
			}.value
			guard let (root, path, branches) = found else { return NSSound.beep() }
			let names = branches.local + branches.remote
			guard !names.isEmpty, let ref = choose(from: names, in: window) else { return }
			let data = await Task.detached(priority: .userInitiated) { git.contents(path: path, at: ref, in: root) }.value
			guard let old = text(data, charset: doc.format.charset) else {
				let alert = NSAlert()
				alert.messageText = Strings.compare.notInBranch(branch: ref)
				alert.runModal()
				return
			}
			let name = url.lastPathComponent
			show(CompareWindow(title: name, old: old, new: doc.text.rope.string,
			                   oldLabel: "\(name) (\(ref))", newLabel: Strings.common.inEditor(name: name),
			                   onRevert: editorRevert(doc)))
		}
	}

	private static func choose(from names: [String], in window: NSWindow?) -> String? {
		let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 280, height: 26), pullsDown: false)
		popup.addItems(withTitles: names)
		let alert = NSAlert()
		alert.messageText = Strings.compare.chooseBranch
		alert.accessoryView = popup
		alert.addButton(withTitle: Strings.compare.compare)
		alert.addButton(withTitle: Strings.common.cancel)
		return alert.runModal() == .alertFirstButtonReturn ? popup.titleOfSelectedItem : nil
	}
}
