import AppKit
import MinorUI

/// Type Hierarchy: a section of the bottom panel with the parents and the descendants of the
/// type at the caret, for PHP from the index, for Go from gopls. Return or a double click opens a type, a click only shows it.
@MainActor
final class HierarchyPanel: ResultsPanel {
	private unowned let project: Project

	private final class Node: ResultRow {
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
		var childCount: Int { children.count }
		func child(_ index: Int) -> any ResultRow { children[index] }
	}

	private var nodes: [Node] = []
	private var generation = 0

	init(project: Project) {
		self.project = project
		super.init(label: Strings.panel.hierarchy)
		status.stringValue = Strings.panel.hierarchyEmpty
	}

	/// Shows the hierarchy of the type at `offset` of the document, or says there is none.
	func show(_ doc: FileDocument, at offset: Int) {
		generation += 1
		let gen = generation
		if let (server, uri) = project.languageServers.endpoint(for: doc) { return showGo(server, uri, offset, doc.text.rope, gen) }
		guard let url = doc.url, PHPAutoload.isPHP(url.path) else { return apply(nil, Strings.panel.noHierarchy) }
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
			@MainActor func convert(_ node: PHPTypeHierarchy.Node) -> Node {
				let file = node.path.map { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : root.appendingPathComponent($0) }
				return Node(title: node.name, kind: node.kind, url: file,
				            range: node.nameRange.map { Int($0.lowerBound)..<Int($0.upperBound)}, children: node.children.map(convert))
			}
			let groups = [Node(title: Strings.panel.supertypes, children: up.map(convert), isGroup: true),
			              Node(title: Strings.panel.subtypes, children: down.map(convert), isGroup: true)]
			apply(groups, name)
		}
	}

	/// The interfaces a Go type satisfies and the types that satisfy it. gopls names all of them at once,
	/// so there is no deeper level.
	private func showGo(_ server: LanguageServer, _ uri: String, _ offset: Int, _ rope: Rope, _ gen: Int) {
		status.stringValue = ""
		Task { [weak self] in
			let item = try? await server.hierarchyItem(ofTypes: true, uri: uri, offset: offset, in: rope)
			var groups: [Node] = []
			if let item {
				for (kind, title) in [(HierarchyKind.supertypes, Strings.panel.supertypes), (.subtypes, Strings.panel.subtypes)] {
					var children: [Node] = []
					for type in ((try? await server.hierarchy(kind, of: item)) ?? []).sorted(by: { ($0.name, $0.key) < ($1.name, $1.key) }) {
						let target = await NavigationTarget.resolve([type.location], encoding: server.positionEncoding).first
						children.append(Node(title: type.name, kind: type.isInterface ? .interfaceType : .classType, url: target?.url, range: target?.range))
					}
					groups.append(Node(title: title, children: children, isGroup: true))
				}
			}
			guard let self, gen == generation else { return }
			apply(item == nil ? nil : groups, item?.name ?? Strings.panel.noHierarchy)
		}
	}

	private func apply(_ groups: [Node]?, _ message: String) {
		nodes = groups ?? []
		reloadRows()
		status.stringValue = message
	}

	// MARK: Opening

	/// Types lie in other files, passing them with the arrow keys would open each.
	override var followsArrows: Bool { false }

	override func openSelected(focusEditor: Bool, record: Bool) {
		guard let node = outline.item(atRow: outline.selectedRow) as? Node, let url = node.url, let range = node.range else { return }
		if focusEditor { recordJump() }
		(NSApp.delegate as? AppDelegate)?.open(url, range: range)
	}

	// MARK: Outline

	override var rowCount: Int { nodes.count }
	override func row(_ index: Int) -> any ResultRow { nodes[index] }

	override func cell(for row: any ResultRow) -> NSView? {
		guard let node = row as? Node else { return nil }
		let cell = cell("TypeRow", icon: true)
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
