import AppKit
import MinorUI

/// The files of one change in their folders, as in the project tree. A folder stands for everything in it.
@MainActor
final class ChangedFilesTree: NSScrollView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
	final class Node {
		let name: String
		/// Relative to the project.
		let path: String
		fileprivate(set) var children: [Node] = []
		fileprivate(set) var file: ChangeHistory.File?
		/// The folder itself, when it moved.
		fileprivate(set) var folder: ChangeHistory.File?

		init(name: String, path: String) { (self.name, self.path) = (name, path) }

		var files: [ChangeHistory.File] { file.map { [$0] } ?? [folder].compactMap(\.self) + children.flatMap(\.files) }
	}

	private(set) var roots: [Node] = []
	/// The selection changed. Nil when there is none, which means all of the files.
	var onSelect: (() -> Void)?
	/// Nodes to take back or make again.
	var onRevert: ((_ files: [ChangeHistory.File], _ isRedo: Bool) -> Void)?
	var onOpen: ((URL) -> Void)?
	private let outline = NSOutlineView()

	init() {
		super.init(frame: .zero)
		let column = NSTableColumn(identifier: .init("file"))
		outline.addTableColumn(column)
		outline.outlineTableColumn = column
		outline.headerView = nil
		outline.style = .sourceList
		MinorMetrics.list.apply(to: outline)
		outline.dataSource = self
		outline.delegate = self
		outline.target = self
		outline.doubleAction = #selector(openClicked(_:))
		outline.setAccessibilityLabel(Strings.localHistory.changedFiles)
		let menu = NSMenu()
		menu.delegate = self
		menu.autoenablesItems = false
		outline.menu = menu
		documentView = outline
		hasVerticalScroller = true
		autohidesScrollers = true
		drawsBackground = false
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }

	var selected: Node? { outline.item(atRow: outline.selectedRow) as? Node }

	/// Shows the files with everything open and `path`, a file or folder, selected.
	func show(_ files: [ChangeHistory.File], root: String, selecting path: String?) {
		roots = Self.nodes(files, root: root)
		outline.reloadData()
		outline.expandItem(nil, expandChildren: true)
		let row = path.flatMap { path in (0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? Node)?.path == path } }
		if let row { outline.selectRowIndexes([row], byExtendingSelection: false) } else { outline.deselectAll(nil) }
	}

	/// Folders first, each in the order of names.
	static func nodes(_ files: [ChangeHistory.File], root: String) -> [Node] {
		let top = Node(name: "", path: "")
		// A moved folder is there before a file of the same name could be.
		for file in files.sorted(by: { ($0.folder == .itself ? 0 : 1) < ($1.folder == .itself ? 0 : 1) }) {
			let path = file.current.hasPrefix(root + "/") ? String(file.current.dropFirst(root.count + 1)) : file.current
			var node = top
			for part in path.split(separator: "/").map(String.init) {
				if let known = node.children.first(where: { $0.name == part && $0.file == nil }) {
					node = known
				} else {
					let child = Node(name: part, path: node.path.isEmpty ? part : node.path + "/" + part)
					node.children.append(child)
					node = child
				}
			}
			if file.folder == .itself { node.folder = file } else { node.file = file }
		}
		func sort(_ node: Node) {
			node.children.sort { ($0.file == nil ? 0 : 1, $0.name.lowercased()) < ($1.file == nil ? 0 : 1, $1.name.lowercased()) }
			node.children.forEach(sort)
		}
		sort(top)
		return top.children
	}

	// MARK: Outline

	func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { ((item as? Node)?.children ?? roots).count }
	func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { ((item as? Node)?.children ?? roots)[index] }
	func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? Node)?.children.isEmpty == false }
	func outlineViewSelectionDidChange(_ notification: Notification) { onSelect?() }

	func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
		guard let node = item as? Node else { return nil }
		let cell = NSTableCellView(), text = NSTextField(labelWithString: node.name), icon = NSImageView()
		let isUndone = node.files.allSatisfy(\.isUndone)
		FileIcon.show(node.name, isDirectory: node.file == nil, in: icon, pointSize: TreeRow.symbolSize)
		text.font = MinorMetrics.list.font
		text.lineBreakMode = .byTruncatingMiddle
		if isUndone {
			text.stringValue = node.name + " – " + Strings.localHistory.undone
			text.textColor = .tertiaryLabelColor
		}
		text.toolTip = node.path
		for view in [icon, text] as [NSView] {
			view.translatesAutoresizingMaskIntoConstraints = false
			cell.addSubview(view)
			view.centerYAnchor.constraint(equalTo: cell.centerYAnchor).isActive = true
		}
		NSLayoutConstraint.activate([
			icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
			icon.widthAnchor.constraint(equalToConstant: 16),
			icon.heightAnchor.constraint(equalToConstant: 16),
			text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
			text.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -2),
		])
		cell.textField = text
		return cell
	}

	@objc private func openClicked(_ sender: Any?) {
		guard let file = (outline.item(atRow: outline.clickedRow) as? Node)?.file else { return }
		onOpen?(URL(fileURLWithPath: file.current))
	}

	func menuNeedsUpdate(_ menu: NSMenu) {
		menu.removeAllItems()
		guard let node = outline.item(atRow: outline.clickedRow) as? Node else { return }
		for item in Self.actions(for: node.files, named: node.name, run: { [weak self] in self?.onRevert?($0, $1) }) { menu.addItem(item) }
		guard let file = node.file else { return }
		menu.addItem(.separator())
		menu.addItem(MenuAction(Strings.welcome.open) { [weak self] in self?.onOpen?(URL(fileURLWithPath: file.current)) })
	}

	/// Taking the files back and making them again, whichever can be done.
	static func actions(for files: [ChangeHistory.File], named name: String?, run: @escaping @MainActor ([ChangeHistory.File], Bool) -> Void) -> [NSMenuItem] {
		[false, true].compactMap { isRedo in
			let wanted = files.filter { $0.isUndone == isRedo }, name = Self.name(name, of: wanted)
			return wanted.isEmpty ? nil : MenuAction(title(isRedo: isRedo, name)) { run(wanted, isRedo) }
		}
	}

	/// What a part is called. A moved folder takes the whole change with it.
	static func name(_ name: String?, of files: [ChangeHistory.File]) -> String? { files.contains { $0.folder != nil } ? nil : name }

	static func title(isRedo: Bool, _ name: String?) -> String {
		guard let name else { return isRedo ? Strings.localHistory.redoChange : Strings.localHistory.undoChange }
		return isRedo ? Strings.localHistory.redoPart(name: name) : Strings.localHistory.undoPart(name: name)
	}
}
