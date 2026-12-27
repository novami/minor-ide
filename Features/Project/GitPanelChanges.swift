import AppKit
import MinorUI

/// The tree of changed files: its rows, what is selected and the context menu.
extension GitPanel: NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
	/// The selected files, a selected folder stands for the files in it.
	var selectedChanges: [GitChange] {
		var seen = Set<String>()
		return table.selectedRowIndexes.compactMap { table.item(atRow: $0) as? GitNode }
			.flatMap(\.changes).filter { seen.insert($0.path).inserted }
	}

	/// The rows a context menu acts on: the selection when clicked inside it.
	private var targetChanges: [GitChange] {
		let clicked = table.clickedRow
		guard clicked >= 0, !table.selectedRowIndexes.contains(clicked),
		      let node = table.item(atRow: clicked) as? GitNode else { return selectedChanges }
		return node.changes
	}

	func menuNeedsUpdate(_ menu: NSMenu) {
		menu.removeAllItems()
		let changes = targetChanges
		guard !changes.isEmpty else { return }
		menu.autoenablesItems = false
		func add(_ title: String, _ action: Selector, enabled: Bool = true) {
			let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
			item.target = self
			item.isEnabled = enabled
		}
		let single = changes.count == 1 ? changes[0] : nil
		if let single, single.kind == .conflicted {
			add(Strings.conflict.resolveMenu.withEllipsis, #selector(resolveConflictItem(_:)), enabled: !busy)
		}
		add(Strings.git.showDiff, #selector(showDiffItem(_:)), enabled: single != nil)
		add(Strings.git.openFile, #selector(openFileItem(_:)), enabled: single.map { $0.kind != .deleted } ?? false)
		menu.addItem(.separator())
		add(Strings.git.stage, #selector(stageItem(_:)), enabled: !busy && !Self.stageable(changes).isEmpty)
		add(Strings.git.unstage, #selector(unstageItem(_:)), enabled: !busy && changes.contains { $0.staging != .none })
		menu.addItem(.separator())
		add(Strings.git.discard.withEllipsis, #selector(discard(_:)), enabled: !busy && changes.contains(where: \.canDiscard))
		menu.addItem(.separator())
		add(Strings.server.uploadToServer.withEllipsis, #selector(uploadItems(_:)))
		MenuIcons.apply(to: menu)
	}

	@objc private func uploadItems(_ sender: Any?) { upload(targetChanges) }

	/// Git › Upload Changed Files…
	@objc func uploadChanges(_ sender: Any?) { upload(state.changes) }

	/// A renamed file still has its earlier name on the server.
	private func upload(_ changes: [GitChange]) {
		guard project.isTrusted, let root, let window = view.window else { return }
		let files = changes.flatMap { change in
			[UploadFilesSheet.File(path: change.path, isUntracked: change.kind == .untracked)] + (change.original.map { [.init(path: $0)] } ?? [])
		}
		UploadFilesSheet.present(files, in: root, project: project, over: window)
	}

	@objc private func stageItem(_ sender: Any?) { stage(Self.stageable(targetChanges)) }
	@objc private func unstageItem(_ sender: Any?) { unstage(targetChanges.filter { $0.staging != .none }) }
	@objc private func resolveConflictItem(_ sender: Any?) { targetChanges.first.map(resolveConflict) }
	@objc private func showDiffItem(_ sender: Any?) { targetChanges.first.map(showDiff) }

	@objc private func openFileItem(_ sender: Any?) {
		guard let root, let change = targetChanges.first, let app = NSApp.delegate as? AppDelegate else { return }
		app.open(root.appendingPathComponent(change.path), from: project)
	}

	@objc func rowOpened(_ sender: Any?) {
		guard let node = table.item(atRow: table.clickedRow) as? GitNode else { return }
		if let change = node.change {
			if change.kind == .conflicted { resolveConflict(change) } else { showDiff(change) }
		} else if table.isItemExpanded(node) {
			table.collapseItem(node)
		} else {
			table.expandItem(node)
		}
	}

	@objc private func discard(_ sender: Any?) {
		let changes = targetChanges.filter(\.canDiscard)
		guard let window = view.window, !changes.isEmpty else { return }
		let alert = NSAlert()
		alert.messageText = changes.count == 1 ? Strings.git.discardQuestion(name: changes[0].path)
			: Strings.git.discardSeveralQuestion(count: changes.count)
		alert.informativeText = Strings.git.discardDetail
		alert.addButton(withTitle: Strings.git.discard).hasDestructiveAction = true
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { [weak self] response in
			// Saved first, so the copy in the Trash is what the editor shows.
			guard response == .alertFirstButtonReturn, let self, save(changes) else { return }
			perform { git, root -> Result<Void, GitFailure> in
				for change in changes {
					if case .failure(let failure) = git.discard(change, in: root) { return .failure(failure) }
				}
				return .success(())
			}
		}
	}

	// MARK: Table

	func reloadTree(selecting selected: Set<String>) {
		tree = GitNode.grouped(state.changes)
		rebuilding = true
		table.reloadData()
		for node in tree { expand(node) }
		rebuilding = false
		func rows(_ node: GitNode) -> [Int] {
			let own = node.change.map { selected.contains($0.path) } == true ? [table.row(forItem: node)] : []
			return own + node.children.flatMap(rows)
		}
		table.selectRowIndexes(IndexSet(tree.flatMap(rows).filter { $0 >= 0 }), byExtendingSelection: false)
		fitColumn()
		showPreview()
	}

	@objc func listResized() { fitColumn(measuring: false) }

	/// The column as wide as the longest row, so a long name scrolls sideways.
	func fitColumn(measuring: Bool = true) {
		guard let column = table.tableColumns.first else { return }
		if measuring {
			widestRow = 0
			for row in 0..<table.numberOfRows {
				guard let node = table.item(atRow: row) as? GitNode else { continue }
				let indent = CGFloat(table.level(forRow: row) + 1) * table.indentationPerLevel
				widestRow = max(widestRow, ceil(indent + 8 + 16 + 2 + MinorMetrics.iconSize + 4 + Self.label(node).size().width + 12))
			}
		}
		let width = max(widestRow, listScroll.steadyWidth)
		if column.width != width { column.width = width }
	}

	private static let font = MinorMetrics.list.font

	/// The name of a row with its note: the number of files of a folder, the old name of a rename.
	private static func label(_ node: GitNode) -> NSAttributedString {
		guard let change = node.change else {
			let text = NSMutableAttributedString(string: node.name, attributes: [.font: font])
			text.append(NSAttributedString(string: "  ·  " + Strings.common.fileCount(count: node.changes.count),
			                               attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
			return text
		}
		let color = look(change.kind).2
		let text = NSMutableAttributedString(string: node.name, attributes: [.font: font, .foregroundColor: color])
		if let original = change.original {
			text.append(NSAttributedString(string: "  ← " + original,
			                               attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
		}
		return text
	}

	private func expand(_ node: GitNode) {
		guard !node.children.isEmpty, !collapsed.contains(node.path) else { return }
		table.expandItem(node)
		node.children.forEach(expand)
	}

	func outlineViewItemDidCollapse(_ notification: Notification) {
		guard !rebuilding, let node = notification.userInfo?["NSObject"] as? GitNode else { return }
		collapsed.insert(node.path)
		fitColumn()
	}

	func outlineViewItemDidExpand(_ notification: Notification) {
		guard !rebuilding, let node = notification.userInfo?["NSObject"] as? GitNode else { return }
		collapsed.remove(node.path)
		fitColumn()
	}

	func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
		(item as? GitNode)?.children.count ?? tree.count
	}

	func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
		(item as? GitNode)?.children[index] ?? tree[index]
	}

	func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
		!((item as? GitNode)?.children.isEmpty ?? true)
	}

	func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
		guard let node = item as? GitNode else { return nil }
		let id = NSUserInterfaceItemIdentifier("ChangeRow")
		let cell = outlineView.makeView(withIdentifier: id, owner: self) as? GitChangeCell ?? GitChangeCell(id)
		cell.check.target = self
		cell.check.action = #selector(toggle(_:))
		cell.check.state = switch node.staging {
		case .none: .off
		case .partial: .mixed
		case .full: .on
		}
		cell.check.isEnabled = !busy
		FileIcon.show(node.name, isDirectory: node.change == nil, in: cell.icon)
		cell.textField?.attributedStringValue = Self.label(node)
		guard let change = node.change else {
			cell.check.setAccessibilityLabel(Strings.git.inCommit(name: node.name))
			let path = node.path.hasPrefix(GitNode.unversioned) ? node.path == GitNode.unversioned ? node.name
				: String(node.path.dropFirst(GitNode.unversioned.count)) : node.path
			cell.textField?.setAccessibilityLabel(path)
			cell.toolTip = path
			return cell
		}
		let (_, kind, _) = Self.look(change.kind)
		cell.check.setAccessibilityLabel(Strings.git.inCommit(name: change.path))
		cell.textField?.setAccessibilityLabel(kind + ", " + change.path)
		cell.toolTip = kind + ": " + change.path
		return cell
	}

	static func look(_ kind: GitChange.Kind) -> (String, String, NSColor) {
		switch kind {
		case .modified: ("M", Strings.git.modified, .systemBlue)
		case .added: ("A", Strings.git.added, .systemGreen)
		case .deleted: ("D", Strings.git.deleted, .systemGray)
		case .renamed: ("R", Strings.git.renamed, .systemPurple)
		case .untracked: ("?", Strings.git.untracked, .systemRed)
		case .conflicted: ("!", Strings.git.conflicted, .systemOrange)
		}
	}

	func outlineViewSelectionDidChange(_ notification: Notification) {
		if !rebuilding { showPreview() }
	}
}

/// A folder or a changed file in the tree of changes.
final class GitNode {
	var name: String
	var path: String
	let change: GitChange?
	var children: [GitNode] = []

	init(name: String, path: String, change: GitChange? = nil) {
		self.name = name
		self.path = path
		self.change = change
	}

	/// The changed files in this node and below it.
	var changes: [GitChange] { change.map { [$0] } ?? children.flatMap(\.changes) }

	var staging: GitChange.Staging {
		let all = changes
		if all.allSatisfy({ $0.staging == .full }) { return .full }
		return all.allSatisfy { $0.staging == .none } ? .none : .partial
	}

	/// The path of the group of files Git does not track yet, and the start of its folders'.
	static let unversioned = "\u{1}"

	/// The changes Git tracks, then the others in a group of their own at the bottom.
	static func grouped(_ changes: [GitChange]) -> [GitNode] {
		let untracked = changes.filter { $0.kind == .untracked }
		var nodes = tree(changes.filter { $0.kind != .untracked })
		guard !untracked.isEmpty else { return nodes }
		let group = GitNode(name: Strings.git.unversioned, path: unversioned)
		group.children = tree(untracked)
		func mark(_ node: GitNode) {
			guard node.change == nil else { return }
			node.path = unversioned + node.path
			node.children.forEach(mark)
		}
		group.children.forEach(mark)
		nodes.append(group)
		return nodes
	}

	/// Folders first, then files by name, a folder holding only one folder is joined with it.
	static func tree(_ changes: [GitChange]) -> [GitNode] {
		let root = GitNode(name: "", path: "")
		for change in changes {
			let isFolder = change.path.hasSuffix("/")
			let parts = change.path.split(separator: "/").map(String.init)
			guard let last = parts.last else { continue }
			var parent = root
			for (i, part) in parts.dropLast().enumerated() {
				let path = parts[...i].joined(separator: "/")
				if let existing = parent.children.first(where: { $0.change == nil && $0.path == path }) {
					parent = existing
				} else {
					let node = GitNode(name: part, path: path)
					parent.children.append(node)
					parent = node
				}
			}
			parent.children.append(GitNode(name: isFolder ? last + "/" : last, path: change.path, change: change))
		}
		func finish(_ node: GitNode) {
			node.children.sort {
				let (a, b) = ($0.change == nil, $1.change == nil)
				return a != b ? a : $0.name.localizedStandardCompare($1.name) == .orderedAscending
			}
			for child in node.children where child.change == nil {
				while child.children.count == 1, let only = child.children.first, only.change == nil {
					child.name += "/" + only.name
					child.path = only.path
					child.children = only.children
				}
				finish(child)
			}
		}
		finish(root)
		return root.children
	}
}

/// A check box and the file.
final class GitChangeCell: NSTableCellView {
	let check = NSButton(checkboxWithTitle: "", target: nil, action: nil)
	let icon = NSImageView()

	init(_ id: NSUserInterfaceItemIdentifier) {
		super.init(frame: .zero)
		identifier = id
		check.allowsMixedState = true
		check.controlSize = .small
		let text = NSTextField(labelWithString: "")
		text.lineBreakMode = .byClipping // the column is as wide as the longest name
		text.alignment = .left
		text.setContentHuggingPriority(.defaultLow, for: .horizontal)
		check.setContentHuggingPriority(.required, for: .horizontal)
		check.setContentCompressionResistancePriority(.required, for: .horizontal)
		icon.imageScaling = .scaleProportionallyDown
		textField = text
		for v in [check, icon, text] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			addSubview(v)
		}
		NSLayoutConstraint.activate([
			check.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
			check.centerYAnchor.constraint(equalTo: centerYAnchor),
			icon.leadingAnchor.constraint(equalTo: check.trailingAnchor, constant: 2),
			icon.centerYAnchor.constraint(equalTo: centerYAnchor),
			icon.widthAnchor.constraint(equalToConstant: MinorMetrics.iconSize),
			icon.heightAnchor.constraint(equalToConstant: MinorMetrics.iconSize),
			text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 4),
			text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
			text.centerYAnchor.constraint(equalTo: centerYAnchor),
		])
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }
}
