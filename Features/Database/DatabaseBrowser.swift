import AppKit
import MinorUI

/// The Database section of the right panel: the saved connections and, below them, the tables
/// and columns of the opened one.
@MainActor
final class DatabaseBrowser: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
	/// "Tables" or "Views" with what is in it.
	private final class GroupItem {
		let isViews: Bool
		let tables: [TableItem]
		init(isViews: Bool, tables: [TableItem]) {
			self.isViews = isViews
			self.tables = tables
		}
	}

	private final class TableItem {
		let table: SchemaTable
		/// Columns, indexes, foreign keys and triggers, nil until read.
		var sections: [SectionItem]?
		var loading = false
		init(_ table: SchemaTable) { self.table = table }
	}

	private final class SectionItem {
		enum Kind { case columns, indexes, foreignKeys, triggers }
		let kind: Kind
		let children: [Any]
		init(_ kind: Kind, _ children: [Any]) {
			self.kind = kind
			self.children = children
		}
	}

	private final class ColumnItem {
		let column: SchemaColumn
		let foreignKey: Bool
		init(_ column: SchemaColumn, foreignKey: Bool) {
			self.column = column
			self.foreignKey = foreignKey
		}
	}

	/// An index, foreign key or trigger.
	private final class ObjectItem {
		let object: SchemaObject
		let symbol: String
		init(_ object: SchemaObject, symbol: String) {
			self.object = object
			self.symbol = symbol
		}
	}

	let view = NSSplitView()
	private let project: Project
	private let schema = NSView()
	private let title = NSTextField(labelWithString: "")
	private let message = NSTextField(wrappingLabelWithString: "")
	private let outline = ResultsOutline()
	private let scroll = NSScrollView()
	private var opened: DatabaseTarget?
	private var groups: [GroupItem] = []
	private var tables: [TableItem] { groups.flatMap(\.tables) }
	/// Raised by every load, so a slow earlier one is dropped.
	private var loads = 0
	private var observer: NSObjectProtocol?

	init(project: Project) {
		self.project = project
		super.init()
		build()
		let workspace = project.databases
		workspace.onChange.append { [weak self] in self?.connectionsChanged() }
		observer = NotificationCenter.default.addObserver(forName: .databaseSchemaDidChange, object: workspace, queue: .main) { [weak self] _ in
			MainActor.assumeIsolated { self?.reload() }
		}
	}

	private func build() {
		title.font = .systemFont(ofSize: 13, weight: .semibold)
		title.lineBreakMode = .byTruncatingTail
		title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		message.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		message.textColor = .secondaryLabelColor
		message.isSelectable = true
		func button(_ symbol: String, _ label: String, _ action: Selector) -> NSButton {
			let b = NSButton(image: NSImage.symbol(symbol, label), target: self, action: action)
			b.bezelStyle = .toolbar
			b.showsBorderOnlyWhileMouseInside = true
			b.symbolConfiguration = .init(pointSize: 15, weight: .regular)
			b.toolTip = label
			b.widthAnchor.constraint(equalToConstant: 30).isActive = true
			b.heightAnchor.constraint(equalToConstant: 28).isActive = true
			return b
		}
		let bar = NSStackView(views: [
			title,
			button("square.and.pencil", Strings.database.newQuery, #selector(newQuery(_:))),
			button("arrow.clockwise", Strings.common.refresh, #selector(refresh(_:))),
			button("xmark", Strings.database.disconnect, #selector(disconnect(_:))),
		])
		bar.spacing = 6

		let column = NSTableColumn(identifier: .init("schema"))
		outline.addTableColumn(column)
		outline.outlineTableColumn = column
		outline.headerView = nil
		outline.style = .plain
		MinorMetrics.list.apply(to: outline)
		outline.rowHeight = Self.rowHeight
		outline.columnAutoresizingStyle = .noColumnAutoresizing
		outline.dataSource = self
		outline.delegate = self
		outline.target = self
		outline.doubleAction = #selector(showData(_:))
		outline.onReturn = { [weak self] in self?.showData(nil) }
		outline.setAccessibilityLabel(Strings.database.schema)
		let menu = NSMenu()
		menu.delegate = self
		outline.menu = menu
		scroll.documentView = outline
		scroll.hasVerticalScroller = true
		scroll.hasHorizontalScroller = true
		scroll.postsFrameChangedNotifications = true
		NotificationCenter.default.addObserver(self, selector: #selector(panelResized(_:)),
		                                       name: NSView.frameDidChangeNotification, object: scroll)
		scroll.autohidesScrollers = true
		scroll.drawsBackground = false
		for v in [bar, message, scroll] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			schema.addSubview(v)
		}
		NSLayoutConstraint.activate([
			bar.topAnchor.constraint(equalTo: schema.topAnchor, constant: 6),
			bar.leadingAnchor.constraint(equalTo: schema.leadingAnchor, constant: 10),
			bar.trailingAnchor.constraint(equalTo: schema.trailingAnchor, constant: -10),
			message.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 4),
			message.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
			message.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
			scroll.topAnchor.constraint(equalTo: message.bottomAnchor, constant: 4),
			scroll.leadingAnchor.constraint(equalTo: schema.leadingAnchor),
			scroll.trailingAnchor.constraint(equalTo: schema.trailingAnchor),
			scroll.bottomAnchor.constraint(equalTo: schema.bottomAnchor),
		])

		var list = SavedList.databases
		list.open = { [weak self] row in self?.open(row) ?? false }
		view.isVertical = false
		view.dividerStyle = .thin
		let connections = SavedListView(list, project: project)
		for v in [connections, schema] {
			v.translatesAutoresizingMaskIntoConstraints = false
			view.addArrangedSubview(v)
		}
		// The divider is the user's. The schema takes what the panel gains.
		view.setHoldingPriority(.defaultLow + 1, forSubviewAt: 0)
		connections.heightAnchor.constraint(greaterThanOrEqualToConstant: 60).isActive = true
		schema.heightAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
		schema.isHidden = true
	}

	// MARK: Connection

	/// Connects and lists the tables, false when the connection is no longer saved.
	func open(_ row: SavedRow) -> Bool {
		let workspace = project.databases
		guard let target = workspace.targets.first(where: { $0.id == row.id && $0.scope == row.scope }) else { return false }
		opened = target
		groups = []
		outline.reloadData()
		if schema.isHidden {
			schema.isHidden = false
			view.layoutSubtreeIfNeeded()
			view.setPosition(min(160, view.bounds.height / 3), ofDividerAt: 0)
		}
		project.query.select(target)
		reload()
		return true
	}

	private func connectionsChanged() {
		guard let opened else { return }
		guard let current = project.databases.targets.first(where: { $0.isSame(opened) }) else { return disconnect(nil) }
		guard current != opened else { return }
		self.opened = current
		groups = []
		outline.reloadData()
		reload()
	}

	/// Reads the tables again, keeping expanded ones open.
	private func reload() {
		guard let target = opened else { return }
		loads += 1
		let load = loads
		title.stringValue = target.connection.name
		title.textColor = target.connection.production ? .systemRed : .labelColor
		if groups.isEmpty { show(Strings.common.connecting) }
		Task {
			do {
				let tables = try await project.databases.session(for: target).tables()
				guard load == loads, opened == target else { return }
				let expanded = Set(self.tables.filter { outline.isItemExpanded($0) }.map(\.table.displayName))
				let collapsedGroups = Set(groups.filter { !outline.isItemExpanded($0) }.map(\.isViews))
				let known = Set(groups.map(\.isViews))
				groups = [false, true].compactMap { isViews in
					let members = tables.filter { $0.isView == isViews }.map(TableItem.init)
					return members.isEmpty ? nil : GroupItem(isViews: isViews, tables: members)
				}
				outline.reloadData()
				for group in groups {
					// A group opens at first sight and keeps what the user chose afterwards.
					if !known.contains(group.isViews) || !collapsedGroups.contains(group.isViews) { outline.expandItem(group) }
					for item in group.tables where expanded.contains(item.table.displayName) { outline.expandItem(item) }
				}
				updateWidth()
				show(tables.isEmpty ? Strings.database.noTables : "")
			} catch is CancellationError {
				// Closed or interrupted. Refresh reads again.
				if load == loads { show("") }
			} catch {
				guard load == loads else { return }
				groups = []
				outline.reloadData()
				show(error.localizedDescription, isError: true)
			}
		}
	}

	private func loadSections(_ item: TableItem) {
		guard let target = opened, item.sections == nil, !item.loading else { return }
		item.loading = true
		Task {
			defer { item.loading = false }
			do {
				let session = try await project.databases.session(for: target)
				let table = item.table
				let columns = try await session.columns(of: table)
				var extras: [SectionItem] = []
				var foreignColumns: Set<String> = []
				// What the user may not read is left out instead of failing the whole table.
				if !table.isView {
					async let indexes = try? session.indexes(of: table)
					async let keys = try? session.foreignKeys(of: table)
					async let triggers = try? session.triggers(of: table)
					let extra: [(SectionItem.Kind, String, [SchemaObject]?)] = await [
						(.indexes, "list.number", indexes), (.foreignKeys, "link", keys), (.triggers, "bolt", triggers),
					]
					for (kind, symbol, objects) in extra {
						guard let objects else { continue }
						extras.append(SectionItem(kind, objects.map { ObjectItem($0, symbol: symbol) }))
						if kind == .foreignKeys { foreignColumns = Set(objects.flatMap(\.columns)) }
					}
				}
				let sections = [SectionItem(.columns, columns.map { ColumnItem($0, foreignKey: foreignColumns.contains($0.name)) })] + extras
				item.sections = sections
				outline.reloadItem(item, reloadChildren: true)
				for section in sections where section.kind == .columns { outline.expandItem(section) }
				updateWidth()
			} catch is CancellationError {
				outline.collapseItem(item)
			} catch {
				outline.collapseItem(item)
				show(error.localizedDescription, isError: true)
			}
		}
	}

	private func show(_ text: String, isError: Bool = false) {
		message.stringValue = text
		message.textColor = isError ? .systemRed : .secondaryLabelColor
	}

	// MARK: Actions

	@objc private func refresh(_ sender: Any?) {
		tables.forEach { $0.sections = nil }
		reload()
	}

	@objc private func disconnect(_ sender: Any?) {
		if let opened { project.databases.disconnect(opened) }
		opened = nil
		loads += 1
		groups = []
		outline.reloadData()
		schema.isHidden = true
	}

	@objc private func newQuery(_ sender: Any?) {
		if let opened { project.query.select(opened) }
		(NSApp.delegate as? AppDelegate)?.newQuery(in: project)
	}

	private var clicked: Any? {
		let row = outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
		return outline.item(atRow: row)
	}

	@objc private func showData(_ sender: Any?) {
		guard let item = clicked as? TableItem, let target = opened,
		      let window = view.window?.delegate as? DocumentWindow else { return }
		Task {
			do {
				let session = try await project.databases.session(for: target)
				window.showQueryPanel()
				project.query.select(target)
				project.query.run(session.selectAll(from: item.table), on: target, editing: item.table)
			} catch is CancellationError {
				// The connection changed meanwhile.
			} catch {
				show(error.localizedDescription, isError: true)
			}
		}
	}

	@objc private func copyName(_ sender: Any?) {
		let name = (clicked as? TableItem)?.table.displayName ?? (clicked as? ColumnItem)?.column.name
			?? (clicked as? ObjectItem)?.object.name
		guard let name else { return }
		NSPasteboard.general.clearContents()
		NSPasteboard.general.setString(name, forType: .string)
	}

	func menuNeedsUpdate(_ menu: NSMenu) {
		menu.removeAllItems()
		guard clicked != nil else { return }
		if clicked is TableItem {
			menu.addItem(withTitle: Strings.database.showData, action: #selector(showData(_:)), keyEquivalent: "").target = self
		}
		menu.addItem(withTitle: Strings.database.copyName, action: #selector(copyName(_:)), keyEquivalent: "").target = self
	}

	// MARK: Outline

	/// Taller rows and larger icons than the other lists, the schema is browsed more than read.
	private static let rowHeight: CGFloat = 28
	private static let iconSize: CGFloat = 20
	private static let font = NSFont.systemFont(ofSize: 13)

	/// The colour of a row's symbol, so tables, views, keys and links tell apart at a glance.
	private static func tint(_ symbol: String) -> NSColor {
		switch symbol {
		case "tablecells": .systemBlue
		case "eye": .systemTeal
		case "key": .systemOrange
		case "link": .systemPurple
		case "bolt": .systemYellow
		default: .secondaryLabelColor
		}
	}

	func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
		children(of: item).count
	}

	func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
		children(of: item)[index]
	}

	func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
		if let section = item as? SectionItem { return !section.children.isEmpty }
		return item is GroupItem || item is TableItem
	}

	private func children(of item: Any?) -> [Any] {
		switch item {
		case nil: groups
		case let group as GroupItem: group.tables
		case let table as TableItem: table.sections ?? []
		case let section as SectionItem: section.children
		default: []
		}
	}

	func outlineViewItemWillExpand(_ notification: Notification) {
		if let item = notification.userInfo?["NSObject"] as? TableItem { loadSections(item) }
	}

	func outlineViewItemDidExpand(_ notification: Notification) { updateWidth() }
	func outlineViewItemDidCollapse(_ notification: Notification) { updateWidth() }

	/// The text and symbol of a row.
	private func content(of item: Any) -> (text: NSAttributedString, symbol: String)? {
		let font = Self.font
		let secondary: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
		func detailed(_ name: String, _ detail: String) -> NSAttributedString {
			let text = NSMutableAttributedString(string: name, attributes: [.font: font])
			if !detail.isEmpty { text.append(NSAttributedString(string: "  " + detail, attributes: secondary)) }
			return text
		}
		switch item {
		case let group as GroupItem:
			let title = group.isViews ? Strings.database.viewsGroup : Strings.database.tablesGroup
			let text = NSMutableAttributedString(string: title, attributes: [.font: MinorMetrics.list.boldFont])
			text.append(NSAttributedString(string: "  \(group.tables.count)", attributes: secondary))
			return (text, group.isViews ? "eye" : "tablecells")
		case let item as TableItem:
			return (NSAttributedString(string: item.table.displayName, attributes: [.font: font]), item.table.isView ? "eye" : "tablecells")
		case let section as SectionItem:
			let (title, symbol): (String, String) = switch section.kind {
			case .columns: (Strings.database.columnsGroup, "list.bullet")
			case .indexes: (Strings.database.indexesGroup, "list.number")
			case .foreignKeys: (Strings.database.foreignKeysGroup, "link")
			case .triggers: (Strings.database.triggersGroup, "bolt")
			}
			let text = NSMutableAttributedString(string: title, attributes: section.children.isEmpty ? secondary : [.font: font])
			text.append(NSAttributedString(string: "  \(section.children.count)", attributes: secondary))
			return (text, symbol)
		case let item as ColumnItem:
			let column = item.column
			var detail = column.type
			if column.notNull { detail += " NOT NULL" }
			return (detailed(column.name, detail), column.primaryKey ? "key" : item.foreignKey ? "link" : "circle.fill")
		case let item as ObjectItem:
			return (detailed(item.object.name, item.object.detail), item.symbol)
		default:
			return nil
		}
	}

	func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
		guard let (text, symbol) = content(of: item) else { return nil }
		let image = NSImageView(image: NSImage.symbol(symbol, nil))
		image.symbolConfiguration = .init(pointSize: symbol == "circle.fill" ? 6 : 16, weight: .regular)
		image.contentTintColor = Self.tint(symbol)
		image.widthAnchor.constraint(equalToConstant: Self.iconSize).isActive = true
		// Long names are never wrapped or cut, the list scrolls sideways instead.
		let label = NSTextField(labelWithAttributedString: text)
		label.lineBreakMode = .byClipping
		label.usesSingleLineMode = true
		label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		let stack = NSStackView(views: [image, label])
		stack.spacing = 6
		stack.translatesAutoresizingMaskIntoConstraints = false
		let cell = NSTableCellView()
		cell.textField = label
		cell.addSubview(stack)
		NSLayoutConstraint.activate([
			stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
			stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
		])
		cell.toolTip = text.string
		return cell
	}

	/// Makes the column as wide as the longest visible row, or as the panel when that is wider.
	private func updateWidth() {
		var widest: CGFloat = 0
		for row in 0..<outline.numberOfRows {
			guard let item = outline.item(atRow: row), let text = content(of: item)?.text else { continue }
			let indent = CGFloat(outline.level(forItem: item) + 1) * outline.indentationPerLevel
			widest = max(widest, indent + Self.iconSize + 6 + ceil(text.size().width) + 24)
		}
		let column = outline.tableColumns[0]
		let width = max(widest, scroll.contentSize.width)
		column.minWidth = width
		column.width = width
	}

	@objc private func panelResized(_ note: Notification) { updateWidth() }
}
