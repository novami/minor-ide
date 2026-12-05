import AppKit

/// SQL: a section of the bottom panel that runs statements from the editor against a chosen
/// connection and lists the result.
@MainActor
final class QueryPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuItemValidation {
	/// The choices of how many rows of a result are read, and the preference holding one.
	static let rowLimits = [100, 500, 1000, 5000, 10_000]
	private static let rowLimitKey = "SQLRowLimit"

	let view = NSView()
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
	/// The running statement and the session it runs in.
	private var running: Task<Void, Never>?
	private var runningSession: (any DatabaseSession)?
	/// The last statement left a transaction open on this connection.
	private var transaction: DatabaseTarget?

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
		for b in [stopButton, writes] { b.controlSize = .small }
		status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		status.textColor = .secondaryLabelColor
		status.isSelectable = true
		status.maximumNumberOfLines = 4
		status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

		table.style = .plain
		table.rowSizeStyle = .small
		table.usesAlternatingRowBackgroundColors = true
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
		for format in ["CSV", "JSON"] {
			let item = menu.addItem(withTitle: Strings.database.exportAs(format: format).withEllipsis,
			                        action: #selector(exportResult(_:)), keyEquivalent: "")
			item.target = self
			item.representedObject = format
		}
		table.menu = menu
		let scroll = NSScrollView()
		scroll.documentView = table
		scroll.hasVerticalScroller = true
		scroll.hasHorizontalScroller = true
		scroll.autohidesScrollers = true

		let bar = NSStackView(views: [connections, limit, stopButton, writes])
		bar.spacing = 8
		for v in [bar, status, scroll] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			view.addSubview(v)
		}
		NSLayoutConstraint.activate([
			bar.topAnchor.constraint(equalTo: view.topAnchor, constant: 6),
			bar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
			bar.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -8),
			connections.widthAnchor.constraint(lessThanOrEqualToConstant: 280),
			status.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 4),
			status.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
			status.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
			scroll.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 4),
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
	}

	@objc private func pickedLimit(_ sender: Any?) {
		UserDefaults.standard.set(Self.rowLimits[limit.indexOfSelectedItem], forKey: Self.rowLimitKey)
	}

	@objc private func picked(_ sender: Any?) {
		let i = connections.indexOfSelectedItem - 1
		guard targets.indices.contains(i) else { return }
		select(targets[i])
	}

	/// Chooses the connection statements run against. Ignored while one runs.
	func select(_ target: DatabaseTarget) {
		guard running == nil else { return }
		workspace.remembered = target
		guard selected != target else { return }
		selected = target
		show(QueryResult())
		report("")
		update()
	}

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

	/// How statements of the editor are split for the chosen connection.
	var dialect: SQLStatements.Dialect {
		switch selected?.connection.kind {
		case .mysql: .mysql
		case .postgresql: .postgresql
		case .sqlite, nil: .sqlite
		}
	}

	/// `on`: the connection the statement was made for. It does not run against another one.
	func run(_ sql: String, on expected: DatabaseTarget? = nil) {
		guard running == nil, expected == nil || expected == selected else { return NSSound.beep() }
		guard let target = selected else {
			return report(targets.isEmpty ? Strings.database.noConnections : Strings.database.chooseConnectionFirst)
		}
		show(QueryResult())
		report(Strings.common.running)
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
				show(result)
				report(Self.summary(result, seconds: (ContinuousClock.now - started) / .seconds(1)))
				if result.wrote { workspace.schemaChanged() }
			} catch is CancellationError {
				finish()
				report(Strings.database.cancelled)
			} catch {
				finish()
				report(error.localizedDescription, isError: true)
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
		status.textColor = isError ? .systemRed : .secondaryLabelColor
		if !text.isEmpty {
			NSAccessibility.post(element: view, notification: .announcementRequested,
			                     userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
		}
	}

	// MARK: Result

	private func show(_ result: QueryResult) {
		self.result = QueryResult()
		table.reloadData()
		while let column = table.tableColumns.last { table.removeTableColumn(column) }
		let font = NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
		let digit = ("0" as NSString).size(withAttributes: [.font: font]).width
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
		table.scroll(.zero)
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

	func numberOfRows(in tableView: NSTableView) -> Int { result.rows.count }

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		guard let tableColumn, let column = Int(tableColumn.identifier.rawValue),
		      result.rows.indices.contains(row), result.rows[row].indices.contains(column) else { return nil }
		let id = NSUserInterfaceItemIdentifier("value")
		let field = tableView.makeView(withIdentifier: id, owner: self) as? NSTextField ?? {
			let f = NSTextField(labelWithString: "")
			f.identifier = id
			f.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
			f.lineBreakMode = .byTruncatingTail
			f.usesSingleLineMode = true
			return f
		}()
		let value = result.rows[row][column]
		field.stringValue = Self.text(value).replacingOccurrences(of: "\n", with: "↵")
		switch value {
		case .null, .blob: field.textColor = .tertiaryLabelColor
		default: field.textColor = .labelColor
		}
		switch value {
		case .integer, .real: field.alignment = .right
		default: field.alignment = .natural
		}
		return field
	}

	// MARK: Copying

	func validateMenuItem(_ item: NSMenuItem) -> Bool {
		if item.action == #selector(exportResult(_:)) { return !result.columns.isEmpty }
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
