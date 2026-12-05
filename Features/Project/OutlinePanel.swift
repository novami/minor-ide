import AppKit

/// Outline: a section of the bottom panel with the declarations of the PHP or Go file in the
/// tab in front. Selecting a row shows it in the editor, Return or a double click also moves
/// the focus there. The list follows the edits after a short pause.
@MainActor
final class OutlinePanel: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
	let view = NSView()
	private let status = NSTextField(labelWithString: "")
	private let outline = ResultsOutline()

	private final class Node {
		let item: FileOutline.Item
		let children: [Node]
		init(_ item: FileOutline.Item) { self.item = item; children = item.children.map(Node.init) }
	}

	private var nodes: [Node] = []
	private weak var document: FileDocument?
	private var observer: NSObjectProtocol?
	private var generation = 0

	override init() {
		super.init()
		build()
		status.stringValue = Strings.panel.outlineEmpty
		observer = NotificationCenter.default.addObserver(forName: FileDocument.textDidChange, object: nil, queue: .main) { [weak self] note in
			guard let doc = note.object as? FileDocument else { return }
			MainActor.assumeIsolated {
				guard let self, doc === self.document else { return }
				self.refresh(after: 0.3)
			}
		}
	}

	/// Lists the declarations of the document in front (nil for none).
	func show(_ doc: FileDocument?) {
		guard doc !== document || nodes.isEmpty else { return }
		document = doc
		refresh(after: 0)
	}

	private func refresh(after delay: Double) {
		generation += 1
		let gen = generation
		DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
			MainActor.assumeIsolated { self?.load(gen) }
		}
	}

	private func load(_ gen: Int) {
		guard gen == generation else { return }
		guard let doc = document, let path = doc.url?.path else { return apply(nil) }
		let rope = doc.text.rope
		let source = rope.bytes(in: 0..<rope.byteCount)
		Task { [weak self] in
			let items = await Task.detached { FileOutline.items(path: path, source: source) }.value
			guard let self, gen == generation else { return }
			apply(items)
		}
	}

	private func apply(_ items: [FileOutline.Item]?) {
		nodes = (items ?? []).map(Node.init)
		outline.reloadData()
		outline.expandItem(nil, expandChildren: true)
		status.stringValue = items == nil ? Strings.panel.outlineEmpty : nodes.isEmpty ? Strings.panel.noOutline : ""
	}

	private func build() {
		status.textColor = .secondaryLabelColor
		status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		status.lineBreakMode = .byTruncatingTail
		status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		let column = NSTableColumn(identifier: .init("declaration"))
		outline.addTableColumn(column)
		outline.outlineTableColumn = column
		outline.headerView = nil
		outline.style = .plain
		outline.rowSizeStyle = .small
		outline.rowHeight = 20
		outline.dataSource = self
		outline.delegate = self
		outline.target = self
		outline.action = #selector(rowClicked(_:))
		outline.doubleAction = #selector(rowOpened(_:))
		outline.onReturn = { [weak self] in self?.openSelected(focusEditor: true) }
		outline.setAccessibilityLabel(Strings.panel.outline)
		let scroll = NSScrollView()
		scroll.documentView = outline
		scroll.hasVerticalScroller = true
		scroll.autohidesScrollers = true
		scroll.drawsBackground = false
		for v in [status, scroll] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			view.addSubview(v)
		}
		NSLayoutConstraint.activate([
			status.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
			status.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
			status.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -8),
			scroll.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 6),
			scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
			scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
			scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
		])
	}

	func focus() { view.window?.makeFirstResponder(outline) }

#if DEBUG
	var rowsForSnapshot: [String] {
		(0..<outline.numberOfRows).map { row in
			(outline.item(atRow: row) as? Node).map { String(repeating: "    ", count: outline.level(forRow: row)) + $0.item.name } ?? ""
		}
	}
#endif

	// MARK: Opening

	@objc private func rowClicked(_ sender: Any?) {
		guard outline.clickedRow >= 0 else { return }
		openSelected(focusEditor: false)
	}

	@objc private func rowOpened(_ sender: Any?) { openSelected(focusEditor: true) }

	func outlineViewSelectionDidChange(_ notification: Notification) {
		if NSApp.currentEvent?.type == .keyDown { openSelected(focusEditor: false, record: false) }
	}

	private func openSelected(focusEditor: Bool, record: Bool = true) {
		guard let node = outline.item(atRow: outline.selectedRow) as? Node, let doc = document,
		      let editor = doc.text.views.first(where: { $0.window?.isKeyWindow == true }) ?? doc.text.views.first else { return }
		if record { (view.window?.delegate as? DocumentWindow)?.recordJump() }
		editor.reveal(node.item.range.clamped(to: 0..<doc.text.rope.byteCount))
		if focusEditor { editor.window?.makeFirstResponder(editor) }
	}

	// MARK: Outline

	func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
		(item as? Node)?.children.count ?? nodes.count
	}

	func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
		(item as? Node)?.children[index] ?? nodes[index]
	}

	func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
		!((item as? Node)?.children.isEmpty ?? true)
	}

	func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
		guard let node = item as? Node else { return nil }
		let id = NSUserInterfaceItemIdentifier("DeclarationRow")
		let cell = outlineView.makeView(withIdentifier: id, owner: self) as? NSTableCellView ?? FindInFiles.cell(id, icon: true)
		let symbol = switch node.item.kind {
		case .type: "cube"
		case .function: "function"
		case .method: "f.square"
		case .property: "p.square"
		case .constant: "c.square"
		}
		cell.imageView?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
		cell.imageView?.contentTintColor = .secondaryLabelColor
		cell.textField?.stringValue = node.item.name
		return cell
	}
}
