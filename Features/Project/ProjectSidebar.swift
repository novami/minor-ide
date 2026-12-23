import AppKit
import MinorUI

/// The project's files as a source list. A click on a file opens it. Folders load lazily.
@MainActor
final class ProjectSidebar: FilledScrollView, NSOutlineViewDataSource, NSOutlineViewDelegate {
	let project: Project
	let outline: NSOutlineView = SidebarOutline()
	/// Opens a file (the window puts it in a tab).
	var onOpen: ((URL) -> Void)?
	/// Opens a file in the other pane of the editor (⌥-click, ⌥-Return, context menu).
	var onOpenInSplit: ((URL) -> Void)?
	/// A file or folder was renamed (open windows follow it).
	var onMoved: ((URL, URL) -> Void)?
	private var restoring = false
	/// What the source list keeps left and right of its column.
	private static let margin: CGFloat = 40

	init(project: Project) {
		self.project = project
		super.init(frame: .zero)
		let column = NSTableColumn(identifier: .init("name"))
		column.isEditable = false
		outline.addTableColumn(column)
		outline.outlineTableColumn = column
		outline.headerView = nil
		outline.style = .sourceList
		MinorMetrics.list.apply(to: outline)
		outline.rowHeight = TreeRow.height
		outline.dataSource = self
		outline.delegate = self
		outline.target = self
		outline.action = #selector(clicked(_:))
		outline.autosaveExpandedItems = false
		outline.columnAutoresizingStyle = .noColumnAutoresizing // long names scroll sideways
		outline.setAccessibilityLabel(Strings.sidebar.projectFiles)
		documentView = outline
		hasVerticalScroller = true
		hasHorizontalScroller = true
		autohidesScrollers = true
		drawsBackground = false
		project.onChange.append { [weak self] folder in self?.reload(folder) }
		project.fileKinds.onChange.append { [weak self] in self?.updateColors() }
		NotificationCenter.default.addObserver(self, selector: #selector(updateColors), name: .fileTabsDidChange, object: nil)
		installMenu()
		restoreExpansion()
		contentView.postsBoundsChangedNotifications = true
		NotificationCenter.default.addObserver(self, selector: #selector(scrolled(_:)),
		                                       name: NSView.boundsDidChangeNotification, object: contentView)
	}

	@objc private func scrolled(_ notification: Notification) {
		if window?.isFrontTab == true { project.treeScroll = contentView.bounds.origin }
	}

	/// Expands and scrolls the tree as it was in the tab in front before this one.
	func matchLastTab() {
		restoring = true
		syncExpansion(of: project.root, expanded: !project.rootCollapsed)
		restoring = false
		updateWidth()
		guard let origin = project.treeScroll, origin != contentView.bounds.origin else { return }
		contentView.scroll(to: contentView.constrainBoundsRect(NSRect(origin: origin, size: contentView.bounds.size)).origin)
		reflectScrolledClipView(contentView)
	}

	private func syncExpansion(of node: FileNode, expanded: Bool) {
		if outline.isItemExpanded(node) != expanded {
			if expanded { outline.expandItem(node) } else { outline.collapseItem(node) }
		}
		guard expanded else { return }
		for child in node.children where child.isDirectory { syncExpansion(of: child, expanded: project.expanded.contains(child.url)) }
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }

	/// Expands the folders other tabs had open. The project folder is the single top row,
	/// expanded unless the user collapsed it.
	func restoreExpansion() {
		restoring = true
		defer { restoring = false }
		func expand(_ node: FileNode) {
			for child in node.children where child.isDirectory && project.expanded.contains(child.url) {
				outline.expandItem(child)
				expand(child)
			}
		}
		outline.reloadData()
		if !project.rootCollapsed { outline.expandItem(project.root) }
		expand(project.root)
		updateWidth()
	}

	/// The files changed since the last commit have the colours of the Git section, their folders a dot.
	/// Names ignored by Git or left out of the search are dimmed.
	@objc private func updateColors() {
		let rows = outline.rows(in: outline.visibleRect)
		for row in rows.lowerBound..<rows.upperBound {
			guard let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? TreeCell,
			      let node = outline.item(atRow: row) as? FileNode else { continue }
			showChanges(of: node, in: cell)
		}
	}

	private func showChanges(of node: FileNode, in cell: TreeCell) {
		cell.gitColor = color(node)
		let changes = node.isDirectory ? project.fileKinds.changes(in: node.url) : nil
		let summary = changes.map { changes in
			GitChange.Kind.allCases.compactMap { kind in changes.counts[kind].map { "\(GitPanel.look(kind).1): \($0)" } }.joined(separator: ", ")
		}
		cell.dotColor = changes.map { GitPanel.look($0.kind).2 }
		cell.dot.setAccessibilityLabel(summary)
		let lines = [node === project.root ? project.url.path : nil, summary].compactMap(\.self)
		cell.toolTip = lines.isEmpty ? nil : lines.joined(separator: "\n")
	}

	private func color(_ node: FileNode) -> NSColor? {
		if !node.isDirectory, let kind = project.fileKinds.kind(of: node.url) { return GitPanel.look(kind).2 }
		guard let path = project.paths.relative(node.url.path), !path.isEmpty else { return nil }
		let isDimmed = project.fileKinds.isIgnored(node.url) || project.paths.scope.isLeftOut(path, isDirectory: node.isDirectory)
		return isDimmed ? .secondaryLabelColor : nil
	}

	private func reload(_ folder: FileNode) {
		outline.reloadItem(folder, reloadChildren: true)
		updateWidth()
	}

	/// The sidebar was resized.
	override func tile() {
		super.tile()
		updateWidth()
	}

	/// Makes the column as wide as the longest visible name, or as the sidebar when that is wider.
	private func updateWidth() {
		guard !restoring, let column = outline.tableColumns.first else { return }
		var widest: CGFloat = 0
		for row in 0..<outline.numberOfRows {
			guard let node = outline.item(atRow: row) as? FileNode else { continue }
			let font = node === project.root ? TreeRow.boldFont : TreeRow.font
			let name = ceil((node.name as NSString).size(withAttributes: [.font: font]).width)
			// The icon, the gaps around it and the padding of the label.
			let dot = node.isDirectory ? TreeCell.dotGap + TreeCell.dotSize : 0
			widest = max(widest, outline.frameOfCell(atColumn: 0, row: row).minX + TreeRow.iconSize + name + dot + 17)
		}
		let margin = Self.margin
		let width = max(widest, contentSize.width - margin)
		if abs(column.width - width) >= 1 {
			column.minWidth = width
			column.width = width
		}
		// The source list follows the width of the sidebar, not of its column.
		outline.autoresizingMask = []
		let full = max(contentSize.width, column.width + margin)
		if outline.frame.width != full { outline.setFrameSize(NSSize(width: full, height: outline.frame.height)) }
	}

	/// Selects a file in the tree, expanding its folders.
	func reveal(_ url: URL) {
		guard let node = project.root.node(for: url) else { return }
		var chain: [FileNode] = []
		var p = node.parent
		while let folder = p {
			chain.insert(folder, at: 0)
			p = folder.parent
		}
		for folder in chain { outline.expandItem(folder) }
		let row = outline.row(forItem: node)
		guard row >= 0 else { return }
		outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
		outline.scrollRowToVisible(row)
	}

	@objc private func clicked(_ sender: Any?) {
		guard let node = outline.item(atRow: outline.clickedRow) as? FileNode, !node.isDirectory else { return }
		open(node.url, inSplit: NSApp.currentEvent?.modifierFlags.contains(.option) == true)
	}

	func open(_ url: URL, inSplit: Bool) {
		if inSplit { onOpenInSplit?(url) } else { onOpen?(url) }
	}

	// Return opens the selected file too.
	override func keyDown(with event: NSEvent) {
		if event.keyCode == 36, let node = outline.item(atRow: outline.selectedRow) as? FileNode, !node.isDirectory {
			open(node.url, inSplit: event.modifierFlags.contains(.option))
		} else {
			super.keyDown(with: event)
		}
	}

	// MARK: Data source

	func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
		guard let node = item as? FileNode else { return 1 }
		return node.children.count
	}

	func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
		guard let node = item as? FileNode else { return project.root }
		return node.children[index]
	}

	func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
		(item as? FileNode)?.isDirectory ?? false
	}

	func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
		guard let node = item as? FileNode else { return nil }
		let id = NSUserInterfaceItemIdentifier("cell")
		let cell = outlineView.makeView(withIdentifier: id, owner: self) as? TreeCell ?? {
			let c = TreeCell()
			c.identifier = id
			let image = NSImageView()
			let text = NSTextField(labelWithString: "")
			text.lineBreakMode = .byClipping // the column is as wide as the longest name
			for v in [image, text, c.dot] as [NSView] {
				v.translatesAutoresizingMaskIntoConstraints = false
				c.addSubview(v)
			}
			c.imageView = image
			c.textField = text
			NSLayoutConstraint.activate([
				image.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 4),
				image.centerYAnchor.constraint(equalTo: c.centerYAnchor),
				image.widthAnchor.constraint(equalToConstant: TreeRow.iconSize),
				image.heightAnchor.constraint(equalToConstant: TreeRow.iconSize),
				text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 5),
				text.trailingAnchor.constraint(lessThanOrEqualTo: c.trailingAnchor),
				text.centerYAnchor.constraint(equalTo: c.centerYAnchor),
				c.dot.leadingAnchor.constraint(equalTo: text.trailingAnchor, constant: TreeCell.dotGap),
				c.dot.centerYAnchor.constraint(equalTo: c.centerYAnchor),
				c.dot.widthAnchor.constraint(equalToConstant: TreeCell.dotSize),
				c.dot.heightAnchor.constraint(equalToConstant: TreeCell.dotSize),
			])
			return c
		}()
		cell.textField?.stringValue = node.name
		if let image = cell.imageView { FileIcon.show(node.name, isDirectory: node.isDirectory, in: image, pointSize: TreeRow.symbolSize) }
		cell.textField?.font = node === project.root ? TreeRow.boldFont : TreeRow.font
		showChanges(of: node, in: cell)
		return cell
	}

	func outlineViewItemDidExpand(_ notification: Notification) {
		updateWidth()
		guard !restoring, let node = notification.userInfo?["NSObject"] as? FileNode else { return }
		if node === project.root { project.rootCollapsed = false } else { project.expanded.insert(node.url) }
	}

	func outlineViewItemDidCollapse(_ notification: Notification) {
		updateWidth()
		guard !restoring, let node = notification.userInfo?["NSObject"] as? FileNode else { return }
		if node === project.root { project.rootCollapsed = true } else { project.expanded.remove(node.url) }
	}
}

final class TreeCell: NSTableCellView {
	static let dotSize: CGFloat = 6
	static let dotGap: CGFloat = 5

	/// After the name of a folder with changes.
	let dot: NSImageView = {
		let view = NSImageView(image: .symbol("circle.fill", nil))
		view.imageScaling = .scaleProportionallyUpOrDown
		return view
	}()

	/// nil hides the dot.
	var dotColor: NSColor? {
		didSet { updateColor() }
	}

	/// nil is the usual colour, which a chosen row always has: it would not stand out on its background.
	var gitColor: NSColor? {
		didSet { updateColor() }
	}

	override var backgroundStyle: NSView.BackgroundStyle {
		didSet { updateColor() }
	}

	private func updateColor() {
		let isChosen = backgroundStyle == .emphasized
		let color = isChosen ? .labelColor : gitColor ?? .labelColor
		if let field = textField, field.textColor != color {
			field.textColor = color
			// A source list keeps drawing the old colour until the text itself changes.
			let name = field.stringValue
			field.stringValue = ""
			field.stringValue = name
		}
		dot.isHidden = dotColor == nil
		dot.contentTintColor = isChosen ? .labelColor : dotColor
	}
}

/// The source list sizes a cell to the visible width, this one to the column, so a long name
/// is whole and the sidebar scrolls to its end.
private final class SidebarOutline: NSOutlineView {
	override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
		var frame = super.frameOfCell(atColumn: column, row: row)
		if let width = tableColumns.first?.width { frame.size.width = max(frame.width, width - frame.minX) }
		return frame
	}
}
