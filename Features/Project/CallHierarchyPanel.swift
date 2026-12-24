import AppKit
import MinorUI

/// Call Hierarchy: a section of the bottom panel with the callers and the callees of the PHP
/// or Go function at the caret. Each level is searched when its row is expanded. A caller opens
/// at its call, a callee at its declaration.
@MainActor
final class CallHierarchyPanel: ResultsPanel {
	private unowned let project: Project

	/// A function of either language.
	private struct Call {
		let title: String
		let symbol: String
		/// The first call of a caller, the declaration of anything else. nil when unknown.
		let target: NavigationTarget?
		var count = 1
		var isCertain = true
		/// The same for the same declaration.
		let key: String
		/// Whether its own calls can be searched.
		let hasCalls: Bool
		let search: @MainActor (_ callers: Bool) async -> [Call]
	}

	private final class Node: ResultRow {
		enum Content {
			case group(String)
			case call(Call)
			/// Says that a search runs or found nothing.
			case note(String)
		}

		let content: Content
		/// The function whose calls are below, nil for a row with nothing to search.
		let item: Call?
		let showsCallers: Bool
		/// Declarations from the top to this row, so a recursion ends.
		let path: Set<String>
		/// nil until searched.
		var children: [Node]?
		var isSearching = false

		init(_ content: Content, item: Call? = nil, showsCallers: Bool = false, path: Set<String> = []) {
			(self.content, self.item, self.showsCallers, self.path) = (content, item, showsCallers, path)
			if item == nil { children = [] }
		}

		convenience init(_ call: Call, below parent: Node) {
			let isOpen = call.hasCalls && !parent.path.contains(call.key)
			self.init(.call(call), item: isOpen ? call : nil, showsCallers: parent.showsCallers, path: parent.path.union([call.key]))
		}

		/// Until searched it holds a note, so the row can be expanded.
		private lazy var searching = Node(.note(Strings.findInFiles.searching))
		var childCount: Int { children?.count ?? 1 }
		func child(_ index: Int) -> any ResultRow { children?[index] ?? searching }
	}

	private var nodes: [Node] = []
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
		status.stringValue = Strings.findInFiles.searching
		let rope = doc.text.rope
		let find: @MainActor () async -> Call?
		if let (server, uri) = project.languageServers.endpoint(for: doc) {
			find = {
				guard let item = try? await server.hierarchyItem(ofTypes: false, uri: uri, offset: offset, in: rope) else { return nil }
				return Self.call(item, target: nil, server)
			}
		} else {
			project.startPHPIndex()
			guard let calls = project.phpCalls(for: doc) else { return status.stringValue = Strings.panel.noCallHierarchy }
			find = { await calls.item(at: offset, in: rope).map { Self.call($0, calls) } }
		}
		Task { [weak self] in
			let found = await find()
			guard let self, gen == generation else { return }
			guard let item = found else { return status.stringValue = Strings.panel.noCallHierarchy }
			status.stringValue = item.title
			nodes = [Node(.group(Strings.panel.callers), item: item, showsCallers: true, path: [item.key]),
			         Node(.group(Strings.panel.callees), item: item, path: [item.key])]
			outline.reloadData()
			nodes.forEach { outline.expandItem($0) }
		}
	}

	private func search(_ node: Node) {
		guard node.children == nil, !node.isSearching, let item = node.item else { return }
		node.isSearching = true
		let gen = generation
		Task { [weak self] in
			let rows = await item.search(node.showsCallers)
			guard let self, gen == generation else { return }
			node.isSearching = false
			node.children = rows.map { Node($0, below: node) }
			if rows.isEmpty, case .group = node.content { node.children = [Node(.note(Strings.panel.noCalls))] }
			outline.reloadItem(node, reloadChildren: true)
		}
	}

	private static func call(_ row: PHPCalls.Row, _ calls: PHPCalls) -> Call {
		let item = row.item
		let symbol = switch item.kind {
		case .function: "f.square"
		case .method: "m.square"
		case .file: "doc"
		}
		return Call(title: title(of: item), symbol: symbol, target: row.target, count: item.calls.count, isCertain: item.isCertain, key: item.key,
		            hasCalls: item.kind != .file && item.path != nil) { callers in
			(callers ? await calls.callers(of: item) : await calls.callees(of: item)).map { Self.call($0, calls) }
		}
	}

	/// From gopls.
	private static func call(_ item: HierarchyItem, target: NavigationTarget?, _ server: LanguageServer) -> Call {
		Call(title: item.name + "()", symbol: "f.square", target: target, count: item.calls.count, key: item.key, hasCalls: true) { callers in
			let found = (try? await server.hierarchy(callers ? .callers : .callees, of: item)) ?? []
			var calls: [Call] = []
			for one in found {
				let place = callers ? one.calls.first.map { Location(uri: one.location.uri, range: $0) } ?? one.location : one.location
				calls.append(call(one, target: await NavigationTarget.resolve([place], encoding: server.positionEncoding).first, server))
			}
			return calls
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
			symbol = call.symbol
			var detail: [String] = []
			if let target = call.target {
				detail.append(NavigationController.path(target.url, root: project.url) + ":" + String(target.line.line + 1))
				cell.toolTip = target.line.text.trimmingCharacters(in: .whitespaces)
			}
			if call.count > 1 { detail.append("\(call.count)×") }
			if !call.isCertain { detail.append(Strings.panel.uncertainCall) }
			let text = NSMutableAttributedString(attributedString: Self.text(call.title, detail: detail.map { "  ·  " + $0 }.joined()))
			if !call.isCertain || call.target == nil {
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
