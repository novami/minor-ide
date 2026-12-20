import AppKit
import MinorUI

/// Type Hierarchy: a section of the bottom panel with the parents and the descendants of the PHP
/// type at the caret, from the index. Return or a double click opens a type, a click only shows it.
@MainActor
final class HierarchyPanel: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
	let view = NSView()
	private let status = NSTextField(labelWithString: "")
	private let outline = ResultsOutline()
	private unowned let project: Project

	nonisolated private final class Node {
		let title: String
		let kind: PHPSymbol.Kind?
		let url: URL?
		let range: Range<Int>?
		let children: [Node]
		/// A heading (Supertypes, Subtypes) rather than a type.
		let isGroup: Bool
		init(title: String, kind: PHPSymbol.Kind? = nil, url: URL? = nil, range: Range<Int>? = nil, children: [Node] = [], isGroup: Bool = false) {
			(self.title, self.kind, self.url, self.range, self.children, self.isGroup) = (title, kind, url, range, children, isGroup)
		}
	}

	private var nodes: [Node] = []
	private var generation = 0

	init(project: Project) {
		self.project = project
		super.init()
		outline.dataSource = self
		outline.delegate = self
		outline.target = self
		outline.action = #selector(rowClicked(_:))
		outline.doubleAction = #selector(rowOpened(_:))
		outline.onReturn = { [weak self] in self?.openSelected(record: true) }
		outline.setAccessibilityLabel(Strings.panel.hierarchy)
		outline.embed(in: view, below: status, column: "type")
		status.stringValue = Strings.panel.hierarchyEmpty
	}

	func focus() { view.window?.makeFirstResponder(outline) }

	/// Shows the hierarchy of the type at `offset` of the document, or says there is none.
	func show(_ doc: FileDocument, at offset: Int) {
		guard let url = doc.url, PHPAutoload.isPHP(url.path) else { return apply(nil, Strings.panel.noHierarchy) }
		generation += 1
		let gen = generation
		let indexer = project.startPHPIndex()
		let paths = project.paths, root = project.url
		let rope = doc.text.rope
		let source = rope.bytes(in: 0..<rope.byteCount)
		let path = paths.relative(url.standardizedFileURL.path) ?? url.standardizedFileURL.path
		let open: [String: Rope] = FileDocument.all.reduce(into: [:]) { result, other in
			guard other.isEdited, let file = other.url else { return }
			result[paths.relative(file.standardizedFileURL.path) ?? file.standardizedFileURL.path] = other.text.rope
		}
		status.stringValue = ""
		Task { [weak self] in
			let result = await withCheckedContinuation { (done: CheckedContinuation<(String, [PHPTypeHierarchy.Node], [PHPTypeHierarchy.Node])?, Never>) in
				indexer.whenIdle {
					let index = indexer.index
					let named = PHPDefinition.find(at: offset, source: source, path: path, index: index) { file in
						open[file].map { $0.bytes(in: 0..<$0.byteCount) }
					}.first { PHPTypeHierarchy.isType($0.symbol.kind) }?.symbol
					guard let symbol = named ?? PHPTypeHierarchy.enclosingTypes(at: offset, source: source).last else {
						return done.resume(returning: nil)
					}
					done.resume(returning: (symbol.name, PHPTypeHierarchy.supertypes(of: symbol, index: index),
					                        PHPTypeHierarchy.subtypes(of: symbol.name, index: index)))
				}
			}
			guard let self, gen == generation else { return }
			guard let (name, up, down) = result else { return apply(nil, Strings.panel.noHierarchy) }
			func convert(_ node: PHPTypeHierarchy.Node) -> Node {
				let file = node.path.map { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : root.appendingPathComponent($0) }
				return Node(title: node.name, kind: node.kind, url: file,
				            range: node.nameRange.map { Int($0.lowerBound)..<Int($0.upperBound)}, children: node.children.map(convert))
			}
			let groups = [Node(title: Strings.panel.supertypes, children: up.map(convert), isGroup: true),
			              Node(title: Strings.panel.subtypes, children: down.map(convert), isGroup: true)]
			apply(groups, name)
		}
	}

	private func apply(_ groups: [Node]?, _ message: String) {
		nodes = groups ?? []
		outline.reloadData()
		outline.expandItem(nil, expandChildren: true)
		status.stringValue = message
	}

	// MARK: Opening

	@objc private func rowClicked(_ sender: Any?) {
		guard outline.clickedRow >= 0 else { return }
		openSelected(record: false)
	}

	@objc private func rowOpened(_ sender: Any?) { openSelected(record: true) }

	private func openSelected(record: Bool) {
		guard let node = outline.item(atRow: outline.selectedRow) as? Node, let url = node.url, let range = node.range else { return }
		if record { (view.window?.delegate as? DocumentWindow)?.recordJump() }
		(NSApp.delegate as? AppDelegate)?.open(url, range: range)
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
		let id = NSUserInterfaceItemIdentifier("TypeRow")
		let cell = outlineView.makeView(withIdentifier: id, owner: self) as? NSTableCellView ?? FindInFiles.cell(id, icon: true)
		let symbol = switch node.kind {
		case .interfaceType: "i.square"
		case .traitType: "t.square"
		case .enumType: "e.square"
		case .classType: "c.square"
		default: node.isGroup ? "arrow.triangle.branch" : "questionmark.square"
		}
		cell.imageView?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
		cell.imageView?.contentTintColor = .secondaryLabelColor
		cell.textField?.stringValue = node.title
		cell.textField?.textColor = node.kind == nil && !node.isGroup ? .secondaryLabelColor : .labelColor
		return cell
	}
}
