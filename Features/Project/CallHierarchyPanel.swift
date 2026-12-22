import AppKit
import MinorUI

/// Call Hierarchy: a section of the bottom panel with the callers and the callees of the PHP
/// function or method at the caret. Each level is searched when its row is expanded. A caller opens
/// at its call, a callee at its declaration.
@MainActor
final class CallHierarchyPanel: ResultsPanel {
	private unowned let project: Project

	private final class Node: ResultRow {
		enum Content {
			case group(String)
			case call(PHPCalls.Row)
			/// Says that a search runs or found nothing.
			case note(String)
		}

		let content: Content
		/// The function whose calls are below, nil for a row with nothing to search.
		let item: PHPCallHierarchy.Item?
		let showsCallers: Bool
		/// Declarations from the top to this row, so a recursion ends.
		let path: Set<String>
		/// nil until searched.
		var children: [Node]?
		var isSearching = false

		init(_ content: Content, item: PHPCallHierarchy.Item? = nil, showsCallers: Bool = false, path: Set<String> = []) {
			(self.content, self.item, self.showsCallers, self.path) = (content, item, showsCallers, path)
			if item == nil { children = [] }
		}

		convenience init(_ row: PHPCalls.Row, below parent: Node) {
			let item = row.item
			let isOpen = item.kind != .file && item.path != nil && !parent.path.contains(item.key)
			self.init(.call(row), item: isOpen ? item : nil, showsCallers: parent.showsCallers, path: parent.path.union([item.key]))
		}

		/// Until searched it holds a note, so the row can be expanded.
		private lazy var searching = Node(.note(Strings.findInFiles.searching))
		var childCount: Int { children?.count ?? 1 }
		func child(_ index: Int) -> any ResultRow { children?[index] ?? searching }
	}

	private var nodes: [Node] = []
	private var calls: PHPCalls?
	private var generation = 0

	init(project: Project) {
		self.project = project
		super.init(label: Strings.panel.callHierarchy)
		status.stringValue = Strings.panel.callHierarchyEmpty
	}

	/// Shows the calls of the function at `offset` of the document, or says there is none.
	func show(_ doc: FileDocument, at offset: Int) {
		generation += 1
		let gen = generation
		nodes = []
		outline.reloadData()
		project.startPHPIndex()
		calls = project.phpCalls(for: doc)
		guard let calls else { return status.stringValue = Strings.panel.noCallHierarchy }
		status.stringValue = Strings.findInFiles.searching
		let rope = doc.text.rope
		Task { [weak self] in
			let found = await calls.item(at: offset, in: rope)
			guard let self, gen == generation else { return }
			guard let item = found?.item else { return status.stringValue = Strings.panel.noCallHierarchy }
			status.stringValue = Self.title(of: item)
			nodes = [Node(.group(Strings.panel.callers), item: item, showsCallers: true, path: [item.key]),
			         Node(.group(Strings.panel.callees), item: item, path: [item.key])]
			outline.reloadData()
			nodes.forEach { outline.expandItem($0) }
		}
	}

	private func search(_ node: Node) {
		guard node.children == nil, !node.isSearching, let item = node.item, let calls else { return }
		node.isSearching = true
		let gen = generation
		Task { [weak self] in
			let rows = node.showsCallers ? await calls.callers(of: item) : await calls.callees(of: item)
			guard let self, gen == generation else { return }
			node.isSearching = false
			node.children = rows.map { Node($0, below: node) }
			if rows.isEmpty, case .group = node.content { node.children = [Node(.note(Strings.panel.noCalls))] }
			outline.reloadItem(node, reloadChildren: true)
		}
	}

	private static func title(of item: PHPCallHierarchy.Item) -> String {
		switch item.kind {
		case .file: item.name
		case .function: item.name + "()"
		case .method: (item.type.map { $0.isEmpty ? "class@anonymous::" : PHPDefinition.short($0) + "::" } ?? "") + item.name + "()"
		}
	}

	// MARK: Opening

	/// The calls lie in other files, passing them with the arrow keys would open each.
	override var followsArrows: Bool { false }

	override func openSelected(focusEditor: Bool, record: Bool) {
		guard let node = outline.item(atRow: outline.selectedRow) as? Node, case .call(let row) = node.content, let target = row.target,
		      let (_, editor) = open(target.url, from: project, record: record) else { return }
		reveal(target.range, in: editor, focusEditor: focusEditor)
	}

	// MARK: Outline

	override var rowCount: Int { nodes.count }
	override func row(_ index: Int) -> any ResultRow { nodes[index] }

	/// `@objc` with the selector: the base class does not implement this optional method.
	@objc(outlineViewItemWillExpand:) func outlineViewItemWillExpand(_ notification: Notification) {
		if let node = notification.userInfo?["NSObject"] as? Node { search(node) }
	}

	override func cell(for row: any ResultRow) -> NSView? {
		guard let node = row as? Node else { return nil }
		let cell = cell("CallRow", icon: true)
		let symbol: String?
		cell.toolTip = nil
		switch node.content {
		case .group(let title):
			symbol = node.showsCallers ? "arrow.down.left" : "arrow.up.right"
			cell.textField?.attributedStringValue = Self.text(title, detail: "")
		case .note(let text):
			symbol = nil
			cell.textField?.attributedStringValue = Self.text("", detail: text)
		case .call(let call):
			let item = call.item
			symbol = switch item.kind {
			case .function: "f.square"
			case .method: "m.square"
			case .file: "doc"
			}
			var detail: [String] = []
			if let target = call.target {
				detail.append(NavigationController.path(target.url, root: project.url) + ":" + String(target.line.line + 1))
				cell.toolTip = target.line.text.trimmingCharacters(in: .whitespaces)
			}
			if item.calls.count > 1 { detail.append("\(item.calls.count)×") }
			if !item.isCertain { detail.append(Strings.panel.uncertainCall) }
			let text = NSMutableAttributedString(attributedString: Self.text(Self.title(of: item), detail: detail.map { "  ·  " + $0 }.joined()))
			if !item.isCertain || call.target == nil {
				text.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: NSRange(location: 0, length: text.length))
			}
			cell.textField?.attributedStringValue = text
		}
		cell.imageView?.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
		cell.imageView?.contentTintColor = .secondaryLabelColor
		return cell
	}

#if DEBUG
	// Snapshot mode.
	func expandForSnapshot() {
		for node in nodes.flatMap({ $0.children ?? [] }) { outline.expandItem(node) }
	}

	var rowsForSnapshot: [String] {
		[statusText] + (0..<outline.numberOfRows).map { row in
			let text = (outline.item(atRow: row) as? Node).flatMap { cell(for: $0) as? NSTableCellView }?.textField?.stringValue ?? ""
			return String(repeating: "  ", count: outline.level(forRow: row) + 1) + text
		}
	}
#endif
}
