import AppKit
import MinorUI

/// The Database section of the right panel: a choice of the saved connections and, below it, the
/// tables and columns of the opened one.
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

	/// Redis keys whose names start with the same parts.
	private final class FolderItem {
		let folder: RedisKeyFolder
		let children: [Any]
		init(_ folder: RedisKeyFolder) {
			self.folder = folder
			children = folder.folders.map(FolderItem.init) + folder.keys.map(TableItem.init)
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

	let view = NSView()
	private var picker: SavedPicker?
	private let project: Project
	private let schema = NSView()
	private let message = NSTextField(wrappingLabelWithString: "")
	private let outline = ResultsOutline()
	private let scroll = FilledScrollView()
	/// The tree starts under the message, or at the top while there is none.
	private lazy var scrollBelowMessage = scroll.topAnchor.constraint(equalTo: message.bottomAnchor, constant: 4)
	private lazy var scrollAtTop = scroll.topAnchor.constraint(equalTo: schema.topAnchor)
	private var opened: DatabaseTarget?
	private var groups: [GroupItem] = []
	/// The keys of Redis in place of the groups.
	private var keys: [Any] = []
	private var tables: [TableItem] { groups.flatMap(\.tables) + keys.flatMap(Self.tables) }

	private static func tables(in item: Any) -> [TableItem] {
		(item as? FolderItem)?.children.flatMap(tables) ?? (item as? TableItem).map { [$0] } ?? []
	}
	/// What to select once the tree has it.
	private var wanted: (table: SchemaTable, column: String?)?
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
		BrowserTree.prepare(outline, in: scroll, message: message, label: Strings.database.schema)
		message.isHidden = true
		outline.dataSource = self
		outline.delegate = self
		outline.target = self
		outline.doubleAction = #selector(showData(_:))
		outline.onReturn = { [weak self] in self?.showData(nil) }
		let menu = NSMenu()
		menu.delegate = self
		outline.menu = menu
		scroll.postsFrameChangedNotifications = true
		NotificationCenter.default.addObserver(self, selector: #selector(panelResized(_:)),
		                                       name: NSView.frameDidChangeNotification, object: scroll)
		for v in [message, scroll] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			schema.addSubview(v)
		}
		NSLayoutConstraint.activate([
			message.topAnchor.constraint(equalTo: schema.topAnchor),
			message.leadingAnchor.constraint(equalTo: schema.leadingAnchor, constant: 10),
			message.trailingAnchor.constraint(equalTo: schema.trailingAnchor, constant: -10),
			scroll.leadingAnchor.constraint(equalTo: schema.leadingAnchor),
			scroll.trailingAnchor.constraint(equalTo: schema.trailingAnchor),
			scroll.bottomAnchor.constraint(equalTo: schema.bottomAnchor),
			scrollAtTop, // both views are in `schema` by now, an earlier activation throws
		])

		func button(_ symbol: String, _ label: String, _ action: Selector) -> NSButton {
			SavedPicker.button(symbol, label, target: self, action: action)
		}
		let picker = SavedPicker(.databases, project: project, buttons: [
			button("square.and.pencil", Strings.database.newQuery, #selector(newQuery(_:))),
			button("point.3.connected.trianglepath.dotted", Strings.diagram.title.titleCased, #selector(showDiagram(_:))),
			button("arrow.clockwise", Strings.common.refresh, #selector(refresh(_:))),
			button("xmark", Strings.database.disconnect, #selector(disconnect(_:))),
		], content: schema)
		picker.onPick = { [weak self] row in
			guard let self else { return }
			if let row { open(row) } else { disconnect(nil) }
		}
		self.picker = picker
		view.addSubview(picker)
		picker.translatesAutoresizingMaskIntoConstraints = false
		NSLayoutConstraint.activate([
			picker.topAnchor.constraint(equalTo: view.topAnchor),
			picker.bottomAnchor.constraint(equalTo: view.bottomAnchor),
			picker.leadingAnchor.constraint(equalTo: view.leadingAnchor),
			picker.trailingAnchor.constraint(equalTo: view.trailingAnchor),
		])
	}

	// MARK: Connection

	/// Connects and lists the tables.
	func open(_ row: SavedRow) {
		let workspace = project.databases
		guard let target = workspace.targets.first(where: { $0.id == row.id && $0.scope == row.scope }) else { return }
		picker?.select(row)
		opened = target
		(groups, keys) = ([], [])
		outline.reloadData()
		project.query.select(target)
		reload()
	}

	/// Selects a table or its column in the tree.
	func reveal(_ table: SchemaTable, column: String?, in target: DatabaseTarget) {
		wanted = (table, column)
		if opened == target { return showWanted() }
		if let row = picker?.row(target.id, in: target.scope) { open(row) }
	}

	private func showWanted() {
		// The tables are being read.
		guard let (table, column) = wanted, !groups.isEmpty else { return }
		guard let group = groups.first(where: { $0.tables.contains { $0.table == table } }),
		      let item = group.tables.first(where: { $0.table == table }) else { return wanted = nil }
		outline.expandItem(group)
		var shown: Any = item
		if let column {
			outline.expandItem(item)
			// Reading the columns leads back here.
			guard let sections = item.sections else { return loadSections(item) }
			if let section = sections.first(where: { $0.kind == .columns }) {
				outline.expandItem(section)
				shown = section.children.first { ($0 as? ColumnItem)?.column.name == column } ?? item
			}
		}
		wanted = nil
		let row = outline.row(forItem: shown)
		guard row >= 0 else { return }
		outline.selectRowIndexes([row], byExtendingSelection: false)
		outline.scrollRowToVisible(row)
	}

	private func connectionsChanged() {
		guard let opened else { return }
		guard let current = project.databases.targets.first(where: { $0.isSame(opened) }) else { return disconnect(nil) }
		guard current != opened else { return }
		self.opened = current
		(groups, keys) = ([], [])
		outline.reloadData()
		reload()
	}

	/// Reads the tables again, keeping expanded ones open.
	private func reload() {
		guard let target = opened else { return }
		loads += 1
		let load = loads
		if groups.isEmpty, keys.isEmpty { show(Strings.common.connecting) }
		Task {
			do {
				let session = try await project.databases.session(for: target)
				let tables = try await session.tables()
				guard load == loads, opened == target else { return }
				if let redis = session as? RedisSession { return show(tables, isWhole: !redis.hasMoreKeys) }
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
				showWanted()
			} catch is CancellationError {
				// Closed or interrupted. Refresh reads again.
				if load == loads { show("") }
			} catch {
				guard load == loads else { return }
				(groups, keys) = ([], [])
				outline.reloadData()
				show(error.localizedDescription, isError: true)
			}
		}
	}

	/// The keys of Redis in folders, those open before stay open.
	private func show(_ tables: [SchemaTable], isWhole: Bool) {
		let rows = (0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) }.filter(outline.isItemExpanded)
		let folders = Set(rows.compactMap { ($0 as? FolderItem)?.folder.path }), open = Set(rows.compactMap { ($0 as? TableItem)?.table.name })
		let root = RedisKeyFolder.tree(tables)
		groups = []
		keys = root.folders.map(FolderItem.init) + root.keys.map(TableItem.init)
		outline.reloadData()
		func reopen(_ items: [Any]) {
			for item in items {
				if let item = item as? FolderItem, folders.contains(item.folder.path) {
					outline.expandItem(item)
					reopen(item.children)
				} else if let item = item as? TableItem, open.contains(item.table.name) {
					outline.expandItem(item)
				}
			}
		}
		reopen(keys)
		updateWidth()
		show(tables.isEmpty ? Strings.database.redisNoKeys : isWhole ? "" : Strings.database.redisFirstKeys(count: tables.count))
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
				if !table.isView, table.reference == nil {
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
				if wanted?.table == item.table { showWanted() }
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
		message.isHidden = text.isEmpty
		scrollBelowMessage.isActive = !text.isEmpty
		scrollAtTop.isActive = text.isEmpty
		message.textColor = isError ? .systemRed : .secondaryLabelColor
	}

	// MARK: Actions

	@objc private func refresh(_ sender: Any?) {
		tables.forEach { $0.sections = nil }
		reload()
	}

	@objc private func disconnect(_ sender: Any?) {
		let closing = opened
		// First, as disconnecting reports a change, which would lead back here without end.
		opened = nil
		if let closing { project.databases.disconnect(closing) }
		loads += 1
		(groups, keys) = ([], [])
		outline.reloadData()
		show("")
		// `sender` is the button, nil when the item is gone or changed.
		if sender == nil { picker?.select(nil) } else { picker?.forget() }
	}

	@objc private func newQuery(_ sender: Any?) {
		if let opened { project.query.select(opened) }
		(NSApp.delegate as? AppDelegate)?.newQuery(in: project)
	}

	@objc private func showDiagram(_ sender: Any?) {
		guard let opened, opened.connection.kind != .redis else { return NSSound.beep() }
		project.showDiagram(of: opened)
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
				try await window.showData(of: item.table, in: target)
			} catch is CancellationError {
				// The connection changed meanwhile.
			} catch {
				show(error.localizedDescription, isError: true)
			}
		}
	}

	/// The table of a row, or that of its column.
	private var clickedName: (table: SchemaTable, column: String?)? {
		if let item = clicked as? TableItem { return item.table.reference == nil ? (item.table, nil) : nil }
		guard let item = clicked as? ColumnItem, let table = outline.parent(forItem: outline.parent(forItem: item)) as? TableItem else { return nil }
		return (table.table, item.column.name)
	}

	@objc private func findUsages(_ sender: Any?) {
		guard let (table, column) = clickedName, let target = opened, let window = view.window?.delegate as? DocumentWindow else { return }
		window.showUsages(column.map { table.displayName + "." + $0 } ?? table.displayName) { [weak project] in
			await project?.schemaUsages(of: table, column: column, in: target)
		}
	}

	@objc private func copyName(_ sender: Any?) {
		let name = (clicked as? FolderItem)?.folder.path ?? (clicked as? TableItem)?.table.displayName ?? (clicked as? ColumnItem)?.column.name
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
		if clickedName != nil {
			menu.addItem(withTitle: Strings.menu.findUsages, action: #selector(findUsages(_:)), keyEquivalent: "").target = self
		}
		menu.addItem(withTitle: Strings.database.copyName, action: #selector(copyName(_:)), keyEquivalent: "").target = self
		MenuIcons.apply(to: menu)
	}

	// MARK: Outline

	/// The colour of a row's symbol, so tables, views, keys and links tell apart at a glance.
	private static func tint(_ symbol: String) -> NSColor {
		switch symbol {
		case "tablecells": .systemBlue
		case "eye": .systemTeal
		case "key", "key.horizontal": .systemOrange
		case "folder": .systemBlue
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
		return item is FolderItem || item is GroupItem || item is TableItem
	}

	private func children(of item: Any?) -> [Any] {
		switch item {
		case nil: groups.isEmpty ? keys : groups
		case let folder as FolderItem: folder.children
		case let group as GroupItem: group.tables
		// What is known about a key needs no heading.
		case let key as TableItem where key.table.reference != nil: key.sections?.first?.children ?? []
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
		let font = TreeRow.font
		let secondary: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
		func detailed(_ name: String, _ detail: String) -> NSAttributedString {
			let text = NSMutableAttributedString(string: name, attributes: [.font: font])
			if !detail.isEmpty { text.append(NSAttributedString(string: "  " + detail, attributes: secondary)) }
			return text
		}
		switch item {
		case let group as GroupItem:
			let title = group.isViews ? Strings.database.viewsGroup : Strings.database.tablesGroup
			let text = NSMutableAttributedString(string: title, attributes: [.font: TreeRow.boldFont])
			text.append(NSAttributedString(string: "  (\(group.tables.count))", attributes: secondary))
			return (text, group.isViews ? "eye" : "tablecells")
		case let item as FolderItem:
			return (detailed(item.folder.name + ":", "(\(item.folder.count))"), "folder")
		case let item as TableItem where item.table.reference != nil:
			return (detailed(item.table.name, item.table.detail), "key.horizontal")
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
			text.append(NSAttributedString(string: "  (\(section.children.count))", attributes: secondary))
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
		return BrowserTree.cell(text, symbol: symbol, tint: Self.tint(symbol),
		                        symbolSize: symbol == "circle.fill" ? 7 : TreeRow.symbolSize, toolTip: text.string)
	}

	private func updateWidth() {
		BrowserTree.fitWidth(of: outline, in: scroll) { content(of: $0)?.text }
	}

	@objc private func panelResized(_ note: Notification) { updateWidth() }
}
