import AppKit

/// The Database section of the right panel: the saved connections and, below them, the tables
/// and columns of the opened one.
@MainActor
final class DatabaseBrowser: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
	private final class TableItem {
		let table: SchemaTable
		/// Nil until read.
		var columns: [ColumnItem]?
		var loading = false
		init(_ table: SchemaTable) { self.table = table }
	}

	private final class ColumnItem {
		let column: SchemaColumn
		init(_ column: SchemaColumn) { self.column = column }
	}

	let view = NSSplitView()
	private let project: Project
	private let schema = NSView()
	private let title = NSTextField(labelWithString: "")
	private let message = NSTextField(wrappingLabelWithString: "")
	private let outline = ResultsOutline()
	private var opened: DatabaseTarget?
	private var items: [TableItem] = []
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
		title.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
		title.lineBreakMode = .byTruncatingTail
		title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		message.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		message.textColor = .secondaryLabelColor
		message.isSelectable = true
		func button(_ symbol: String, _ label: String, _ action: Selector) -> NSButton {
			let b = NSButton(image: NSImage.symbol(symbol, label), target: self, action: action)
			b.isBordered = false
			b.toolTip = label
			return b
		}
		let bar = NSStackView(views: [
			title,
			button("square.and.pencil", Strings.database.newQuery, #selector(newQuery(_:))),
			button("arrow.clockwise", Strings.database.refresh, #selector(refresh(_:))),
			button("xmark", Strings.database.disconnect, #selector(disconnect(_:))),
		])
		bar.spacing = 6

		let column = NSTableColumn(identifier: .init("schema"))
		outline.addTableColumn(column)
		outline.outlineTableColumn = column
		outline.headerView = nil
		outline.style = .plain
		outline.rowSizeStyle = .small
		outline.dataSource = self
		outline.delegate = self
		outline.target = self
		outline.doubleAction = #selector(showData(_:))
		outline.onReturn = { [weak self] in self?.showData(nil) }
		outline.setAccessibilityLabel(Strings.database.schema)
		let menu = NSMenu()
		menu.delegate = self
		outline.menu = menu
		let scroll = NSScrollView()
		scroll.documentView = outline
		scroll.hasVerticalScroller = true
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
		// The divider is the user's; the schema takes what the panel gains.
		view.setHoldingPriority(.defaultLow + 1, forSubviewAt: 0)
		connections.heightAnchor.constraint(greaterThanOrEqualToConstant: 60).isActive = true
		schema.heightAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
		schema.isHidden = true
	}

	// MARK: Connection

	/// Connects and lists the tables; false for a kind that cannot be opened yet.
	private func open(_ row: SavedRow) -> Bool {
		let workspace = project.databases
		guard let target = workspace.targets.first(where: { $0.id == row.id && $0.scope == row.scope }),
		      target.connection.kind != .postgresql else { return false }
		opened = target
		items = []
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
		items = []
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
		if items.isEmpty { show(Strings.database.connecting) }
		Task {
			do {
				let tables = try await project.databases.session(for: target).tables()
				guard load == loads, opened == target else { return }
				let expanded = Set(items.filter { outline.isItemExpanded($0) }.map(\.table.displayName))
				items = tables.map(TableItem.init)
				outline.reloadData()
				for item in items where expanded.contains(item.table.displayName) { outline.expandItem(item) }
				show(tables.isEmpty ? Strings.database.noTables : "")
			} catch is CancellationError {
				// Closed or interrupted; Refresh reads again.
				if load == loads { show("") }
			} catch {
				guard load == loads else { return }
				items = []
				outline.reloadData()
				show(error.localizedDescription, isError: true)
			}
		}
	}

	private func loadColumns(_ item: TableItem) {
		guard let target = opened, item.columns == nil, !item.loading else { return }
		item.loading = true
		Task {
			defer { item.loading = false }
			do {
				let columns = try await project.databases.session(for: target).columns(of: item.table)
				item.columns = columns.map(ColumnItem.init)
				outline.reloadItem(item, reloadChildren: true)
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
		items.forEach { $0.columns = nil }
		reload()
	}

	@objc private func disconnect(_ sender: Any?) {
		if let opened { project.databases.disconnect(opened) }
		opened = nil
		loads += 1
		items = []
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
				project.query.run(session.selectAll(from: item.table), on: target)
			} catch is CancellationError {
				// The connection changed meanwhile.
			} catch {
				show(error.localizedDescription, isError: true)
			}
		}
	}

	@objc private func copyName(_ sender: Any?) {
		let name = (clicked as? TableItem)?.table.displayName ?? (clicked as? ColumnItem)?.column.name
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

	func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
		guard let item else { return items.count }
		return (item as? TableItem)?.columns?.count ?? 0
	}

	func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
		if let columns = (item as? TableItem)?.columns { return columns[index] }
		return items[index]
	}

	func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { item is TableItem }

	func outlineViewItemWillExpand(_ notification: Notification) {
		if let item = notification.userInfo?["NSObject"] as? TableItem { loadColumns(item) }
	}

	func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
		let text: NSMutableAttributedString
		let symbol: String
		let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
		if let item = item as? TableItem {
			text = NSMutableAttributedString(string: item.table.displayName, attributes: [.font: font])
			symbol = item.table.isView ? "eye" : "tablecells"
		} else if let column = (item as? ColumnItem)?.column {
			text = NSMutableAttributedString(string: column.name, attributes: [.font: font])
			var detail = column.type
			if column.notNull { detail += " NOT NULL" }
			text.append(NSAttributedString(string: "  " + detail, attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
			symbol = column.primaryKey ? "key" : "circle.fill"
		} else {
			return nil
		}
		let image = NSImageView(image: NSImage.symbol(symbol, nil))
		image.symbolConfiguration = .init(pointSize: symbol == "circle.fill" ? 5 : 11, weight: .regular)
		image.contentTintColor = .secondaryLabelColor
		image.widthAnchor.constraint(equalToConstant: 16).isActive = true
		let label = NSTextField(labelWithAttributedString: text)
		label.lineBreakMode = .byTruncatingTail
		label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		let stack = NSStackView(views: [image, label])
		stack.spacing = 4
		stack.translatesAutoresizingMaskIntoConstraints = false
		let cell = NSTableCellView()
		cell.textField = label
		cell.addSubview(stack)
		NSLayoutConstraint.activate([
			stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
			stack.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor),
			stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
		])
		cell.toolTip = text.string
		return cell
	}
}
