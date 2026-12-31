import AppKit
import MinorUI

/// SQL: a section of the bottom panel that runs statements from the editor against a chosen
/// connection and lists the result.
@MainActor
final class QueryPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSMenuItemValidation {
	/// The choices of how many rows of a result are read, and the preference holding one.
	static let rowLimits = [100, 500, 1000, 5000, 10_000]
	private static let rowLimitKey = "SQLRowLimit"

	/// How the last statement or connection attempt ended, for the header of an SQL editor.
	enum Outcome: Equatable {
		case idle, running, connected, cancelled
		case done(String)
		case failed(String)
	}

	let view = NSView()
	/// Called when the outcome, the connections or the choice changed.
	var onChange: [() -> Void] = []
	private(set) var outcome = Outcome.idle {
		didSet { for handler in onChange { handler() } }
	}
	private let workspace: DatabaseWorkspace
	private let connections = NSPopUpButton()
	private let limit = NSPopUpButton()
	private let stopButton = NSButton(title: "Stop", target: nil, action: nil)
	private let writes = NSButton(checkboxWithTitle: Strings.database.allowWrites, target: nil, action: nil)
	private let status = NSTextField(wrappingLabelWithString: "")
	private let table = ResultTable()
	private var targets: [DatabaseTarget] = []
	private var selected: DatabaseTarget?
	private var result = QueryResult()
	/// Rows of a plan that read a large table whole.
	private var costly: IndexSet = []
	/// The table the result was read from, when its rows can be written back, and the changes
	/// made in the grid that are not applied yet.
	private var editing: (table: SchemaTable, columns: [SchemaColumn], sql: String)?
	private var changes = TableChanges()
	private let review = NSButton(title: "", target: nil, action: nil)
	/// The running statement and the session it runs in.
	private var running: Task<Void, Never>?
	private var runningSession: (any DatabaseSession)?
	/// The last statement left a transaction open on this connection.
	private var transaction: DatabaseTarget?
	private let resultScroll = FilledScrollView()
	/// In place of an empty grid: what is missing, a connection or a statement to run.
	private var emptyState: (view: NSView, noConnection: Bool)?

	init(workspace: DatabaseWorkspace) {
		self.workspace = workspace
		super.init()
		build()
		workspace.onChange.append { [weak self] in self?.reloadConnections() }
		reloadConnections()
	}

	private func build() {
		connections.controlSize = .small
		connections.target = self
		connections.action = #selector(picked(_:))
		connections.setAccessibilityLabel(Strings.database.connection)
		limit.controlSize = .small
		for rows in Self.rowLimits { limit.addItem(withTitle: Strings.database.rowCount(count: rows)) }
		limit.target = self
		limit.action = #selector(pickedLimit(_:))
		limit.toolTip = Strings.database.rowLimit
		limit.setAccessibilityLabel(Strings.database.rowLimit)
		stopButton.title = Strings.database.stop
		stopButton.target = self
		stopButton.action = #selector(stop(_:))
		writes.target = self
		writes.action = #selector(toggleWrites(_:))
		review.target = self
		review.action = #selector(reviewChanges(_:))
		review.isHidden = true
		for b in [stopButton, writes, review] { b.controlSize = .small }
		status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		status.textColor = .secondaryLabelColor
		status.isSelectable = true
		status.maximumNumberOfLines = 4
		status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

		table.style = .plain
		MinorMetrics.dataGrid.apply(to: table)
		table.usesAlternatingRowBackgroundColors = true
		// Lines between the columns and rows, and a frame around the result.
		table.gridStyleMask = [.solidVerticalGridLineMask, .solidHorizontalGridLineMask]
		table.gridColor = MinorStyle.gridLine
		table.allowsMultipleSelection = true
		table.columnAutoresizingStyle = .noColumnAutoresizing
		table.allowsColumnReordering = false
		table.dataSource = self
		table.delegate = self
		table.onCopy = { [weak self] in self?.copyRows() }
		table.setAccessibilityLabel(Strings.database.results)
		let menu = NSMenu()
		menu.addItem(withTitle: Strings.database.copyValue, action: #selector(copyValue(_:)), keyEquivalent: "").target = self
		menu.addItem(withTitle: Strings.database.copyRows, action: #selector(copyRows(_:)), keyEquivalent: "").target = self
		menu.addItem(.separator())
		for (title, action) in [(Strings.database.setNull, #selector(setNull(_:))),
		                        (Strings.database.insertRow, #selector(insertRow(_:))),
		                        (Strings.database.deleteRows, #selector(deleteRows(_:))),
		                        (Strings.database.discardChanges, #selector(discardChanges(_:)))] {
			menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
		}
		menu.addItem(.separator())
		for format in ["CSV", "JSON"] {
			let item = menu.addItem(withTitle: Strings.database.exportAs(format: format).withEllipsis,
			                        action: #selector(exportResult(_:)), keyEquivalent: "")
			item.target = self
			item.representedObject = format
		}
		MenuIcons.apply(to: menu)
		table.menu = menu
		let scroll = resultScroll
		scroll.documentView = table
		scroll.hasVerticalScroller = true
		scroll.hasHorizontalScroller = true
		scroll.autohidesScrollers = true
		scroll.borderType = .lineBorder

		let bar = NSStackView(views: [connections, limit, stopButton, writes, review])
		bar.spacing = 8
		// Without a status its row belongs to the result.
		let top = NSStackView(views: [bar, status])
		top.orientation = .vertical
		top.alignment = .leading
		top.spacing = 4
		status.isHidden = true
		for v in [top, scroll] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			view.addSubview(v)
		}
		// As in the Git section: a low panel grows, a result nobody sees looks as if nothing ran.
		let room = scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 96)
		room.priority = .defaultHigh
		NSLayoutConstraint.activate([
			room,
			top.topAnchor.constraint(equalTo: view.topAnchor, constant: 6),
			top.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
			top.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
			connections.widthAnchor.constraint(lessThanOrEqualToConstant: 280),
			status.widthAnchor.constraint(equalTo: top.widthAnchor),
			scroll.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 6),
			scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
			scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
			scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
		])
	}

	// MARK: Connections

	private func reloadConnections() {
		targets = workspace.targets
		let previous = selected
		selected = previous.flatMap { old in targets.first { $0.isSame(old) } } ?? workspace.remembered
		// With one connection there is nothing to choose. Otherwise the choice is the user's.
		if selected == nil && targets.count == 1 { selected = targets.first }
		if let previous, selected != previous {
			stop(nil)
			show(QueryResult())
			report("")
			outcome = .idle
		}
		connections.removeAllItems()
		connections.autoenablesItems = false
		connections.addItem(withTitle: Strings.database.chooseConnection)
		connections.lastItem?.isEnabled = false
		for target in targets {
			var title = target.connection.name
			if target.connection.production { title += " — " + Strings.savedList.production }
			// Titles may repeat, so the items are added to the menu directly.
			connections.menu?.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
		}
		update()
	}

	private func update() {
		let index = selected.flatMap { s in targets.firstIndex { $0.isSame(s) } }
		connections.selectItem(at: index.map { $0 + 1 } ?? 0)
		connections.isEnabled = running == nil && !targets.isEmpty
		stopButton.isEnabled = running != nil
		writes.isHidden = selected?.connection.production != true
		writes.state = selected.map(workspace.isWritable) == true ? .on : .off
		writes.isEnabled = running == nil
		let stored = UserDefaults.standard.integer(forKey: Self.rowLimitKey)
		limit.selectItem(at: Self.rowLimits.firstIndex(of: stored) ?? Self.rowLimits.firstIndex(of: 1000) ?? 0)
		limit.isEnabled = running == nil
		updateEmptyState()
		for handler in onChange { handler() }
	}

	private func updateEmptyState() {
		let empty = result.columns.isEmpty
		resultScroll.isHidden = empty
		let noConnection = targets.isEmpty
		if let shown = emptyState, !empty || shown.noConnection != noConnection {
			shown.view.removeFromSuperview()
			emptyState = nil
		}
		guard empty, emptyState == nil else { return }
		let state = PanelView.emptyState(title: noConnection ? Strings.panel.noDatabases : "SQL",
		                                 text: noConnection ? Strings.panel.databasesEmpty : Strings.database.panelEmpty)
		state.translatesAutoresizingMaskIntoConstraints = false
		view.addSubview(state)
		NSLayoutConstraint.activate([
			state.centerXAnchor.constraint(equalTo: resultScroll.centerXAnchor),
			state.centerYAnchor.constraint(equalTo: resultScroll.centerYAnchor),
			state.leadingAnchor.constraint(greaterThanOrEqualTo: resultScroll.leadingAnchor, constant: 16),
		])
		emptyState = (state, noConnection)
	}

	@objc private func pickedLimit(_ sender: Any?) {
		UserDefaults.standard.set(Self.rowLimits[limit.indexOfSelectedItem], forKey: Self.rowLimitKey)
	}

	@objc private func picked(_ sender: Any?) {
		let i = connections.indexOfSelectedItem - 1
		guard targets.indices.contains(i) else { return }
		select(targets[i])
	}

	/// Another connection was chosen.
	var onSelect: (() -> Void)?

	/// Chooses the connection statements run against. Ignored while one runs.
	func select(_ target: DatabaseTarget) {
		guard running == nil else { return }
		guard changes.isEmpty else {
			report(Strings.database.pendingChanges, isError: true)
			return update()
		}
		workspace.remembered = target
		guard selected != target else { return }
		selected = target
		show(QueryResult())
		report("")
		outcome = .idle
		update()
		onSelect?()
	}

	/// The saved connections statements can run against.
	var choices: [DatabaseTarget] { targets }

	/// Opens the chosen connection ahead of the first statement, so completion knows its tables.
	func connect() {
		guard running == nil, let target = selected else { return }
		outcome = .running
		running = Task {
			do {
				_ = try await workspace.session(for: target)
				finish()
				outcome = .connected
			} catch is CancellationError {
				finish()
				outcome = .cancelled
			} catch {
				finish()
				outcome = .failed(error.localizedDescription)
			}
		}
		update()
	}

	/// The chosen connection is open, so completion can read its tables.
	var isConnected: Bool { selected.flatMap(workspace.openSession(for:)) != nil }

	@objc private func toggleWrites(_ sender: Any?) {
		guard let target = selected, let window = view.window else { return update() }
		let unlock = writes.state == .on
		let alert = NSAlert()
		if unlock {
			alert.messageText = Strings.database.allowWritesQuestion(name: target.connection.name)
			alert.informativeText = Strings.database.allowWritesInfo
			alert.addButton(withTitle: Strings.database.allowWrites)
		} else if transaction?.isSame(target) == true {
			alert.messageText = Strings.database.rollBackQuestion
			alert.informativeText = Strings.database.rollBackInfo
			alert.addButton(withTitle: Strings.database.rollBack)
		} else {
			return apply(false, target)
		}
		alert.addButton(withTitle: Strings.common.cancel)
		// Neither answer is safe to give by pressing Return without reading.
		alert.buttons[0].keyEquivalent = ""
		alert.buttons[1].keyEquivalent = "\r"
		alert.beginSheetModal(for: window) { [weak self] response in
			if response == .alertFirstButtonReturn { self?.apply(unlock, target) } else { self?.update() }
		}
	}

	private func apply(_ unlock: Bool, _ target: DatabaseTarget) {
		// The saved connection may have changed while the question was open.
		if targets.contains(target) && running == nil {
			workspace.setUnlocked(unlock, target)
			transaction = nil
		}
		update()
	}

	// MARK: Running

	var isRunning: Bool { running != nil }

	/// The connection the statements run against.
	var chosen: DatabaseTarget? { selected }

	/// How statements of the editor are split for the chosen connection.
	var dialect: SQLStatements.Dialect {
		selected?.dialect ?? .sqlite
	}

	/// `on`: the connection the statement was made for. It does not run against another one.
	/// `table`: the rows of the result are those of this table and can be edited.
	func run(_ sql: String, on expected: DatabaseTarget? = nil, editing table: SchemaTable? = nil) {
		run(sql, on: expected, editing: table, explained: nil)
	}

	/// Shows how the server would run a statement. The statement itself does not run.
	func explain(_ sql: String) {
		guard let target = selected else { return run(sql) } // tells what is missing
		guard let question = QueryPlan.question(for: sql, dialect: target.dialect) else {
			NSSound.beep()
			return report(Strings.plan.unsupported, isError: true)
		}
		run(question, on: target, editing: nil, explained: sql)
	}

	/// `explained` is the statement whose plan `sql` asks for.
	private func run(_ sql: String, on expected: DatabaseTarget?, editing table: SchemaTable?, explained: String?) {
		guard running == nil, expected == nil || expected == selected else { return NSSound.beep() }
		guard changes.isEmpty else {
			NSSound.beep()
			return report(Strings.database.pendingChanges, isError: true)
		}
		guard let target = selected else {
			let text = targets.isEmpty ? Strings.database.noConnections : Strings.database.chooseConnectionFirst
			outcome = .failed(text)
			return report(text)
		}
		// The rows read to edit a table are not statements of the user.
		if table == nil, explained == nil { workspace.record(sql, on: target) }
		show(QueryResult())
		report(Strings.common.running)
		outcome = .running
		let started = ContinuousClock.now
		let maxRows = Self.rowLimits[max(limit.indexOfSelectedItem, 0)]
		running = Task {
			do {
				let session = try await workspace.session(for: target)
				try Task.checkCancellation()
				runningSession = session
				let result = try await session.run(sql, limit: maxRows)
				finish()
				transaction = result.inTransaction ? target : nil
				if let explained {
					let summary = show(QueryPlan(result, of: explained, dialect: target.dialect))
					report(summary)
					outcome = .done(summary)
					return
				}
				show(result)
				var summary = Self.summary(result, seconds: (ContinuousClock.now - started) / .seconds(1))
				if let table, !result.columns.isEmpty,
				   let columns = try? await session.columns(of: table), result.columns == columns.map(\.name) {
					if TableEdit.isEditable(result: result.columns, columns: columns) {
						editing = (table, columns, sql)
					} else {
						summary += " · " + Strings.database.noPrimaryKey
					}
					self.table.reloadData()
				}
				report(summary)
				outcome = .done(summary)
				if result.wrote { workspace.schemaChanged() }
			} catch is CancellationError {
				finish()
				report(Strings.database.cancelled)
				outcome = .cancelled
			} catch {
				finish()
				report(error.localizedDescription, isError: true)
				outcome = .failed(error.localizedDescription)
				// Earlier statements of the script may have changed the schema.
				workspace.schemaChanged()
			}
		}
		update()
	}

	private func finish() {
		running = nil
		runningSession = nil
		update()
	}

	@objc func stop(_ sender: Any?) {
		running?.cancel()
		runningSession?.cancel()
	}

	private static func summary(_ result: QueryResult, seconds: Double) -> String {
		var parts: [String] = []
		if !result.columns.isEmpty {
			parts.append(result.truncated ? Strings.database.firstRows(count: result.rows.count)
				: Strings.database.rowCount(count: result.rows.count))
		}
		if result.changes > 0 { parts.append(Strings.database.changedRows(count: result.changes)) }
		if parts.isEmpty { parts.append(Strings.common.done) }
		parts.append(String(format: "%.3f s", seconds))
		if result.inTransaction { parts.append(Strings.database.transactionOpen) }
		return parts.joined(separator: " · ")
	}

	private func report(_ text: String, isError: Bool = false) {
		status.stringValue = text
		status.isHidden = text.isEmpty
		status.textColor = isError ? .systemRed : .secondaryLabelColor
		if !text.isEmpty {
			NSAccessibility.post(element: view, notification: .announcementRequested,
			                     userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
		}
	}

	// MARK: Result

	/// Fills the grid with a plan and returns what it means in a sentence.
	private func show(_ plan: QueryPlan) -> String {
		show(QueryResult(columns: [Strings.plan.step, Strings.plan.table, Strings.plan.index, Strings.plan.rows, Strings.plan.details], rows: plan.steps.map { step in
			let name = switch step.access {
			case .wholeTable: Strings.plan.wholeTable
			case .wholeIndex: Strings.plan.wholeIndex
			case .range: Strings.plan.range
			case .lookup: Strings.plan.lookup
			case .single: Strings.plan.single
			case .other(let name): name
			}
			let start = String(repeating: "    ", count: step.depth) + (step.isCostly ? "⚠︎ " : "")
			return [.text(start + name), .text(step.table + (step.alias.isEmpty ? "" : " " + step.alias)), .text(step.index), step.rows.map { .integer(Int64($0)) } ?? .text(""), .text(step.note)]
		}))
		costly = IndexSet(plan.steps.indices.filter { plan.steps[$0].isCostly })
		table.reloadData()
		let tables = plan.costlyTables
		return tables.isEmpty ? Strings.plan.good : Strings.plan.readsWhole(tables: tables.joined(separator: ", "))
	}

	private func show(_ result: QueryResult) {
		editing = nil
		costly = []
		changes = TableChanges()
		review.isHidden = true
		self.result = QueryResult()
		table.reloadData()
		while let column = table.tableColumns.last { table.removeTableColumn(column) }
		let font = MinorMetrics.dataGrid.font
		let digit = AsciiGlyphs(font: font as CTFont).advances[0x30]
		for (i, name) in result.columns.enumerated() {
			let column = NSTableColumn(identifier: .init(String(i)))
			column.title = name
			let longest = result.rows.prefix(100).map { min(Self.text($0[i]).count, 60) }.max() ?? 0
			column.width = max(60, CGFloat(max(longest, min(name.count, 40))) * digit + 16)
			column.minWidth = 30
			table.addTableColumn(column)
		}
		self.result = result
		table.reloadData()
		// The header covers the start of the document.
		let clip = resultScroll.contentView
		clip.scroll(to: NSPoint(x: -clip.contentInsets.left, y: -clip.contentInsets.top))
		resultScroll.reflectScrolledClipView(clip)
		updateEmptyState()
	}

	private static func text(_ value: DatabaseValue) -> String {
		switch value {
		case .null: "NULL"
		case .integer(let i): String(i)
		case .real(let d): String(d)
		case .text(let s): s
		case .blob(let size): "BLOB (\(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)))"
		}
	}

	func numberOfRows(in tableView: NSTableView) -> Int { result.rows.count + changes.inserts.count }

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		guard let tableColumn, let column = Int(tableColumn.identifier.rawValue), row < numberOfRows(in: tableView),
		      column < result.columns.count else { return nil }
		let id = NSUserInterfaceItemIdentifier("value")
		let field = tableView.makeView(withIdentifier: id, owner: self) as? NSTextField ?? {
			let f = NSTextField(labelWithString: "")
			f.identifier = id
			f.font = MinorMetrics.dataGrid.font
			f.lineBreakMode = .byTruncatingTail
			f.usesSingleLineMode = true
			f.delegate = self
			return f
		}()
		let value = cell(row, column)
		field.stringValue = Self.shown(value)
		field.isEditable = canEdit(row, column)
		switch value {
		case nil, .null?, .blob?: field.textColor = .tertiaryLabelColor
		default: field.textColor = .labelColor
		}
		if costly.contains(row) { field.textColor = .systemOrange }
		if row >= result.rows.count || changes.updates[row]?[column] != nil { field.textColor = .systemGreen }
		if changes.deletes.contains(row) { field.textColor = .systemRed }
		switch value {
		case .integer?, .real?: field.alignment = .right
		default: field.alignment = .natural
		}
		return field
	}

	// MARK: Editing

	private static func shown(_ value: DatabaseValue?) -> String {
		value.map { text($0).replacingOccurrences(of: "\n", with: "↵") } ?? "DEFAULT"
	}

	/// What the grid shows: the changed value, nil for the default of a new row.
	private func cell(_ row: Int, _ column: Int) -> DatabaseValue? {
		if row < result.rows.count { return changes.updates[row]?[column] ?? result.rows[row][column] }
		let values = changes.inserts[row - result.rows.count]
		return column < values.count ? values[column] : nil
	}

	private var isWritable: Bool { selected.map(workspace.isWritable) == true }

	private func canEdit(_ row: Int, _ column: Int) -> Bool {
		guard editing != nil, isWritable, running == nil, !changes.deletes.contains(row) else { return false }
		if row >= result.rows.count { return true }
		let original = result.rows[row][column]
		if case .text(let text) = original, text.contains("\n") { return false }
		return TableEdit.isWhole(original)
	}

	func controlTextDidEndEditing(_ notification: Notification) {
		guard let field = notification.object as? NSTextField else { return }
		let row = table.row(for: field), column = table.column(for: field)
		guard row >= 0, column >= 0, canEdit(row, column), let id = Int(table.tableColumns[column].identifier.rawValue),
		      field.stringValue != Self.shown(cell(row, id)) else { return }
		set(.text(field.stringValue), row, id)
	}

	/// Records `value` for a cell. A value equal to the original is no change.
	private func set(_ value: DatabaseValue, _ row: Int, _ column: Int) {
		if row < result.rows.count {
			let original = result.rows[row][column]
			let same = value == .null ? original == .null : original != .null && Self.text(original) == Self.text(value)
			if same {
				changes.updates[row]?[column] = nil
				if changes.updates[row]?.isEmpty == true { changes.updates[row] = nil }
			} else {
				changes.updates[row, default: [:]][column] = value
			}
		} else {
			let index = row - result.rows.count
			changes.inserts[index][column] = value
		}
		changed()
	}

	private func changed() {
		table.reloadData()
		review.title = Strings.database.reviewChanges(count: changes.count).withEllipsis
		review.isHidden = changes.isEmpty
		if !changes.isEmpty { status.stringValue = Strings.database.pendingChanges }
		status.isHidden = status.stringValue.isEmpty
		status.textColor = .secondaryLabelColor
	}

	/// The cells the menu acts on: the clicked row, or the selected ones when it is one of them.
	private var targetRows: [Int] {
		let clicked = table.clickedRow
		if clicked >= 0, !table.selectedRowIndexes.contains(clicked) { return [clicked] }
		return Array(table.selectedRowIndexes)
	}

	@objc private func setNull(_ sender: Any?) {
		let row = table.clickedRow, column = table.clickedColumn
		guard row >= 0, column >= 0, let id = Int(table.tableColumns[column].identifier.rawValue), canEdit(row, id) else { return }
		set(.null, row, id)
	}

	@objc private func insertRow(_ sender: Any?) {
		guard editing != nil else { return }
		changes.inserts.append(Array(repeating: nil, count: result.columns.count))
		changed()
		table.scrollRowToVisible(numberOfRows(in: table) - 1)
	}

	@objc private func deleteRows(_ sender: Any?) {
		guard editing != nil, isWritable else { return }
		var removed: [Int] = []
		for row in targetRows {
			if row < result.rows.count { changes.deletes.insert(row) } else { removed.append(row - result.rows.count) }
		}
		for index in removed.sorted(by: >) { changes.inserts.remove(at: index) }
		changed()
	}

	@objc private func discardChanges(_ sender: Any?) {
		changes = TableChanges()
		changed()
		report("")
	}

	/// Shows the statements the changes make and applies them when the user agrees.
	@objc private func reviewChanges(_ sender: Any?) {
		guard let editing, let target = selected, let window = view.window, running == nil else { return }
		// The changes make their own transaction.
		guard transaction?.isSame(target) != true else { return report(Strings.database.transactionOpen, isError: true) }
		let statements: [TableEdit.Statement]
		do {
			statements = try TableEdit.statements(for: changes, table: editing.table, columns: editing.columns,
			                                      rows: result.rows, dialect: dialect)
		} catch let problem as TableEdit.Problem {
			return report(Strings.database.cannotEditColumn(name: problem.column), isError: true)
		} catch {
			return report(error.localizedDescription, isError: true)
		}
		guard !statements.isEmpty else { return }
		let alert = NSAlert()
		alert.messageText = Strings.database.applyChangesQuestion
		alert.informativeText = Strings.database.applyChangesDetail(name: target.connection.name)
		let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 560, height: 220))
		text.isEditable = false
		text.font = MinorMetrics.dataGrid.font
		text.string = statements.map(\.sql).joined(separator: "\n")
		text.setAccessibilityLabel(Strings.database.applyChanges)
		let scroll = NSScrollView(frame: text.frame)
		scroll.documentView = text
		scroll.hasVerticalScroller = true
		scroll.borderType = .bezelBorder
		alert.accessoryView = scroll
		alert.addButton(withTitle: Strings.database.applyChanges).hasDestructiveAction = !changes.deletes.isEmpty
		alert.addButton(withTitle: Strings.common.cancel)
		// Neither answer is safe to give by pressing Return without reading.
		alert.buttons[0].keyEquivalent = ""
		alert.buttons[1].keyEquivalent = "\r"
		alert.beginSheetModal(for: window) { [weak self] response in
			guard response == .alertFirstButtonReturn, let self else { return }
			apply(statements, editing: editing, on: target)
		}
	}

	private func apply(_ statements: [TableEdit.Statement], editing: (table: SchemaTable, columns: [SchemaColumn], sql: String),
	                   on target: DatabaseTarget) {
		guard running == nil, selected == target else { return }
		report(Strings.common.running)
		running = Task {
			do {
				let session = try await workspace.session(for: target)
				runningSession = session
				try await TableEdit.apply(statements, on: session)
				finish()
				changes = TableChanges()
				workspace.schemaChanged()
				run(editing.sql, on: target, editing: editing.table)
			} catch is CancellationError {
				finish()
				report(Strings.database.cancelled)
			} catch {
				finish()
				report(error.localizedDescription, isError: true)
			}
		}
		update()
	}

	// MARK: Copying

	func validateMenuItem(_ item: NSMenuItem) -> Bool {
		if item.action == #selector(exportResult(_:)) { return !result.columns.isEmpty }
		if item.action == #selector(setNull(_:)) {
			guard table.clickedRow >= 0, table.clickedColumn >= 0,
			      let id = Int(table.tableColumns[table.clickedColumn].identifier.rawValue) else { return false }
			return canEdit(table.clickedRow, id)
		}
		if item.action == #selector(insertRow(_:)) { return editing != nil && isWritable && running == nil }
		if item.action == #selector(deleteRows(_:)) { return editing != nil && isWritable && running == nil && !targetRows.isEmpty }
		if item.action == #selector(discardChanges(_:)) { return !changes.isEmpty }
		return item.action == #selector(copyValue(_:)) ? table.clickedRow >= 0 && table.clickedColumn >= 0 : table.clickedRow >= 0
	}

	/// The rows shown, as a file. A result cut at the row limit is exported cut.
	@objc private func exportResult(_ sender: NSMenuItem) {
		guard let format = sender.representedObject as? String, !result.columns.isEmpty,
		      let window = view.window else { return }
		let isCSV = format == "CSV"
		let panel = NSSavePanel()
		panel.allowedContentTypes = [isCSV ? .commaSeparatedText : .json]
		panel.nameFieldStringValue = "result." + (isCSV ? "csv" : "json")
		let result = result
		panel.beginSheetModal(for: window) { [weak self] response in
			guard response == .OK, let url = panel.url else { return }
			let text = isCSV ? ResultExport.csv(result) : ResultExport.json(result)
			do {
				try Data(text.utf8).write(to: url, options: .atomic)
				self?.report(Strings.database.exported(count: result.rows.count))
			} catch {
				self?.report(error.localizedDescription, isError: true)
			}
		}
	}

	@objc private func copyValue(_ sender: Any?) {
		let row = table.clickedRow, column = table.clickedColumn
		guard result.rows.indices.contains(row), result.rows[row].indices.contains(column) else { return }
		write(Self.text(result.rows[row][column]))
	}

	@objc private func copyRows(_ sender: Any?) {
		let clicked = table.clickedRow
		let rows = clicked >= 0 && !table.selectedRowIndexes.contains(clicked) ? IndexSet(integer: clicked) : table.selectedRowIndexes
		copy(rows)
	}

	private func copyRows() { copy(table.selectedRowIndexes) }

	/// Tab-separated with a header line, as spreadsheets paste it.
	private func copy(_ rows: IndexSet) {
		guard !rows.isEmpty else { return }
		func line(_ cells: [String]) -> String {
			cells.map { $0.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }.joined(separator: "\t")
		}
		let lines = [line(result.columns)] + rows.filter(result.rows.indices.contains).map { line(result.rows[$0].map(Self.text)) }
		write(lines.joined(separator: "\n"))
	}

	private func write(_ text: String) {
		NSPasteboard.general.clearContents()
		NSPasteboard.general.setString(text, forType: .string)
	}
}

/// The result grid. Edit › Copy copies the selected rows.
private final class ResultTable: NSTableView, NSMenuItemValidation {
	var onCopy: (() -> Void)?

	@objc func copy(_ sender: Any?) { onCopy?() }

	func validateMenuItem(_ item: NSMenuItem) -> Bool {
		item.action == #selector(copy(_:)) ? !selectedRowIndexes.isEmpty : true
	}
}
