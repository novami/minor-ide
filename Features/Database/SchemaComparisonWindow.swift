import AppKit
import MinorUI

/// Database › Migrations › Compare with Database: what a database is missing, has different or has extra against the
/// SQL migrations of the project. The database is only read.
@MainActor
final class SchemaComparisonWindow: ListDetailWindow {
	private enum Row {
		case title(SchemaDifference.Kind, count: Int)
		case difference(SchemaDifference)
	}

	private final class Page: NSView {
		override var isFlipped: Bool { true }
	}

	private weak var project: Project?
	private var target: DatabaseTarget? {
		// Differences of another database do not wait for those of this one.
		didSet { if target != oldValue { rows = [] } }
	}
	private var targets: [DatabaseTarget] = []
	private var rows: [Row] = []
	/// Raised by every comparison, so a slow earlier one is dropped.
	private var comparisons = 0
	private var hasFailed = false
	private let picker = NSPopUpButton()
	private let summary = NSTextField(labelWithString: "")
	private let page = NSStackView()
	private var observers: [any NSObjectProtocol] = []

	init(_ target: DatabaseTarget?, project: Project) {
		self.project = project
		self.target = target
		super.init(title: Strings.migrations.comparison, height: 560, label: Strings.migrations.comparison, empty: " ", listWidth: 330)
		picker.target = self
		picker.action = #selector(choose(_:))
		picker.setAccessibilityLabel(Strings.common.database)
		summary.textColor = .secondaryLabelColor
		summary.font = MinorMetrics.detailFont
		summary.lineBreakMode = .byTruncatingTail
		summary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		let top = NSStackView(views: [picker, SavedPicker.button("arrow.clockwise", Strings.common.refresh, target: self, action: #selector(refresh(_:))), summary])
		top.spacing = 8
		layOut(top: top, right: detailPage(), divider: 340)
		MinorMetrics.list.apply(to: table)
		table.doubleAction = #selector(openRow(_:))
		table.target = self
		onClose = { [weak self] in
			guard let self else { return }
			comparisons += 1
			if self.project?.comparisonWindow === self { self.project?.comparisonWindow = nil }
		}
		let center = NotificationCenter.default
		observers = [
			center.addObserver(forName: .databaseSchemaDidChange, object: project.databases, queue: .main) { [weak self] _ in
				MainActor.assumeIsolated { self?.compare() }
			},
			center.addObserver(forName: .databasesDidChange, object: nil, queue: .main) { [weak self] _ in
				MainActor.assumeIsolated { self?.connectionsChanged() }
			},
		]
		fillPicker()
		compare()
	}

	isolated deinit {
		for observer in observers { NotificationCenter.default.removeObserver(observer) }
	}

	/// The place of the detail, as tall as it needs.
	private func detailPage() -> NSView {
		page.orientation = .vertical
		page.alignment = .leading
		page.spacing = 14
		page.translatesAutoresizingMaskIntoConstraints = false
		let content = Page()
		content.translatesAutoresizingMaskIntoConstraints = false
		content.addSubview(page)
		let scroll = NSScrollView()
		scroll.documentView = content
		scroll.hasVerticalScroller = true
		scroll.autohidesScrollers = true
		scroll.backgroundColor = .textBackgroundColor
		NSLayoutConstraint.activate([
			content.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
			content.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
			content.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
			page.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
			page.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
			page.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
			page.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),
		])
		return scroll
	}

	// MARK: Connection

	private func fillPicker() {
		targets = project?.databases.targets.filter { $0.connection.kind != .redis } ?? []
		picker.removeAllItems()
		// Added to the menu, a popup would drop another connection of the same name.
		for target in targets { picker.menu?.addItem(withTitle: target.connection.name, action: nil, keyEquivalent: "") }
		picker.selectItem(at: target.flatMap { chosen in targets.firstIndex { $0 == chosen } } ?? -1)
	}

	private func connectionsChanged() {
		let old = target
		target = project?.databases.targets.first { found in old.map(found.isSame) ?? false }
		fillPicker()
		if target != old { compare() }
	}

	@objc private func choose(_ sender: Any?) {
		guard targets.indices.contains(picker.indexOfSelectedItem) else { return }
		target = targets[picker.indexOfSelectedItem]
		compare()
	}

	func show(_ target: DatabaseTarget?) {
		if let target, target != self.target {
			self.target = target
			fillPicker()
			compare()
		}
		show()
	}

	// MARK: Comparison

	@objc private func refresh(_ sender: Any?) { compare() }

	/// Does not connect again and again to a server that has refused, each time a file is saved.
	func migrationsChanged() {
		if !hasFailed { compare() }
	}

	func compare() {
		comparisons += 1
		let comparison = comparisons
		guard let project else { return }
		guard let target else { return say(Strings.migrations.chooseConnection) }
		let kind = target.connection.kind
		// Without one the server lists tables of all its databases.
		if kind == .mysql, target.connection.database.isEmpty { return say(Strings.migrations.noDatabase) }
		if rows.isEmpty { say(Strings.common.connecting) }
		Task {
			do {
				guard let migrations = await project.migrations.read() else {
					if comparison == comparisons { say(Strings.migrations.none) }
					return
				}
				let tables = try await project.databases.session(for: target).structures()
				let dialect = target.dialect
				let (found, skipped) = await Task.detached(priority: .userInitiated) {
					(SchemaComparison.differences(migrations, tables, dialect: dialect), SchemaComparison.skipped(migrations, tables))
				}.value
				guard comparison == comparisons else { return }
				show(found, skipped: skipped, folder: migrations.folder)
			} catch is CancellationError {
				if comparison == comparisons { say("", isError: true) }
			} catch {
				if comparison == comparisons { say(error.localizedDescription, isError: true) }
			}
		}
	}

	/// A message in place of the differences.
	private func say(_ text: String, isError: Bool = false) {
		rows = []
		hasFailed = isError
		table.reloadData()
		summary.stringValue = ""
		emptyLabel.stringValue = text
		emptyLabel.textColor = isError ? .systemRed : .secondaryLabelColor
		emptyLabel.isHidden = text.isEmpty
		split.isHidden = true
	}

	private func show(_ found: [SchemaDifference], skipped: [SchemaTable], folder: String) {
		window.subtitle = folder
		let note = skipped.isEmpty ? nil : Strings.migrations.skipped(count: skipped.count)
		let names = skipped.isEmpty ? nil : skipped.prefix(20).map(\.displayName).joined(separator: ", ") + (skipped.count > 20 ? "…" : "")
		if found.isEmpty {
			say([Strings.migrations.same, note, names].compactMap(\.self).joined(separator: "\n"))
			return
		}
		let selected = selected
		rows = SchemaDifference.Kind.allCases.flatMap { kind -> [Row] in
			let of = found.filter { $0.kind == kind }
			return of.isEmpty ? [] : [.title(kind, count: of.count)] + of.map(Row.difference)
		}
		emptyLabel.isHidden = true
		split.isHidden = false
		let count = Strings.migrations.differences(count: found.count { $0.kind != .unsure }) + "."
		summary.stringValue = [count, note, Strings.migrations.onlyRead].compactMap(\.self).joined(separator: " ")
		summary.toolTip = [summary.stringValue, names].compactMap(\.self).joined(separator: "\n")
		table.reloadData()
		let same = rows.firstIndex { if case .difference(let one) = $0 { one.table == selected?.table && one.columns == selected?.columns && one.isOfIndex == selected?.isOfIndex } else { false } }
		table.selectRowIndexes([same ?? 1], byExtendingSelection: false)
		showSelected()
	}

	// MARK: List

	private var selected: SchemaDifference? {
		guard rows.indices.contains(table.selectedRow), case .difference(let one) = rows[table.selectedRow] else { return nil }
		return one
	}

	override var rowCount: Int { rows.count }

	@objc func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
		if case .title = rows[row] { false } else { true }
	}

	override func cell(row: Int) -> NSView? {
		switch rows[row] {
		case .title(let kind, let count):
			let field = NSTextField(labelWithString: Self.title(kind) + " · \(count)")
			field.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
			field.textColor = .secondaryLabelColor
			return Self.cell(NSStackView(views: [field]), textField: field)
		case .difference(let one):
			let name = NSTextField(labelWithString: Self.name(one)), what = NSTextField(labelWithString: Self.what(one))
			name.font = MinorMetrics.list.font
			name.lineBreakMode = .byTruncatingMiddle
			name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
			what.font = MinorMetrics.detailFont
			what.textColor = .secondaryLabelColor
			let icon = NSImageView(image: Self.icon(one.kind))
			let cell = Self.cell(NSStackView(views: [icon, name, what]), textField: name)
			cell.toolTip = name.stringValue
			cell.setAccessibilityLabel([name.stringValue, what.stringValue, Self.title(one.kind)].joined(separator: ", "))
			return cell
		}
	}

	private static func title(_ kind: SchemaDifference.Kind) -> String {
		switch kind {
		case .missing: Strings.migrations.kindMissing
		case .differs: Strings.migrations.kindDiffers
		case .extra: Strings.migrations.kindExtra
		case .unsure: Strings.migrations.kindUnsure
		}
	}

	private static func icon(_ kind: SchemaDifference.Kind) -> NSImage {
		let (symbol, color): (String, NSColor) = switch kind {
		case .missing: ("minus.circle.fill", .systemRed)
		case .differs: ("notequal.circle.fill", .systemOrange)
		case .extra: ("plus.circle.fill", .systemGreen)
		case .unsure: ("questionmark.circle.fill", .systemGray)
		}
		let look = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular).applying(.init(paletteColors: [.white, color]))
		return NSImage.symbol(symbol, title(kind)).withSymbolConfiguration(look) ?? NSImage()
	}

	private static func name(_ one: SchemaDifference) -> String {
		one.columns.isEmpty ? one.table.displayName : one.table.displayName + "." + one.columns.joined(separator: ", ")
	}

	/// Words of SQL stay as they are.
	private static func what(_ one: SchemaDifference) -> String {
		switch one.subject {
		case .table: return Strings.migrations.table
		case .key: return "FOREIGN KEY"
		case .index(let mine, let theirs): return (mine ?? theirs)?.kind.rawValue ?? ""
		case .column(let mine?, let theirs?):
			var parts = one.hasOtherType ? [Strings.migrations.type.lowercased()] : []
			if mine.primaryKey != theirs.primaryKey { parts.append("PRIMARY KEY") }
			if one.hasOtherNull { parts.append("NOT NULL") }
			if one.hasOtherDefault { parts.append("DEFAULT") }
			return parts.joined(separator: ", ")
		case .column: return Strings.migrations.column
		}
	}

	// MARK: Detail

	override func showSelected() {
		for view in page.arrangedSubviews { view.removeFromSuperview() }
		guard let one = selected else { return }
		func label(_ text: String, _ font: NSFont, _ color: NSColor = .labelColor) -> NSTextField {
			let field = NSTextField(wrappingLabelWithString: text)
			field.font = font
			field.textColor = color
			field.isSelectable = true
			return field
		}
		page.addArrangedSubview(label(Self.name(one), .systemFont(ofSize: 17, weight: .semibold)))
		page.addArrangedSubview(label(Self.title(one.kind) + " · " + Self.what(one), .systemFont(ofSize: 13), .secondaryLabelColor))
		let isTheirs = isOnlyInDatabase(one)
		if one.kind == .unsure {
			page.addArrangedSubview(label(isTheirs ? Strings.migrations.extraWhy : Strings.migrations.unsureWhy, .systemFont(ofSize: 13)))
		}
		let lines = lines(of: one)
		if !lines.isEmpty {
			let code = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), bold = NSFont.systemFont(ofSize: 12, weight: .semibold)
			let grid = NSGridView(views: [[NSGridCell.emptyContentView, label(Strings.migrations.byMigrations, bold), label(Strings.migrations.inDatabase, bold)]] + lines.map { line in
				[label(line.name, .systemFont(ofSize: 12), .secondaryLabelColor), label(line.mine, code), label(line.theirs, code, line.isOther ? .systemOrange : .labelColor)]
			})
			grid.columnSpacing = 24
			grid.rowSpacing = 8
			grid.rowAlignment = .firstBaseline
			page.addArrangedSubview(grid)
			// Long types wrap in halves of the same width.
			let first = grid.column(at: 1), second = grid.column(at: 2)
			let room = max(120, min(300, (split.arrangedSubviews.last?.frame.width ?? 600) / 2 - 110))
			(first.width, second.width) = (room, room)
		}
		var buttons: [NSButton] = []
		// What only the database has is in no migration.
		if one.kind != .extra, !isTheirs { buttons.append(button(Strings.migrations.openMigration.titleCased, #selector(openMigration(_:)))) }
		if one.kind != .missing { buttons.append(button(Strings.migrations.showInDatabase.titleCased, #selector(showInDatabase(_:)))) }
		if !buttons.isEmpty { page.addArrangedSubview(NSStackView(views: buttons)) }
	}

	/// The migrations do not know the table, or they only might have made it.
	private func isOnlyInDatabase(_ one: SchemaDifference) -> Bool {
		project?.migrations.schema?.tables.contains { $0.displayName.caseInsensitiveCompare(one.table.displayName) == .orderedSame } != true
	}

	private struct Line {
		let name: String, mine: String, theirs: String
		var isOther = false
	}

	private func lines(of one: SchemaDifference) -> [Line] {
		let none = "–"
		func text(_ column: SchemaColumn) -> String {
			([column.type] + (column.primaryKey ? ["PRIMARY KEY"] : column.notNull ? ["NOT NULL"] : [])).filter { !$0.isEmpty }.joined(separator: " ")
		}
		func text(_ key: TableStructure.ForeignKey?) -> String {
			key.map { $0.target + ($0.targetColumns.isEmpty ? "" : " (" + $0.targetColumns.joined(separator: ", ") + ")") } ?? none
		}
		func word(_ value: Bool?) -> String { value.map { $0 ? Strings.migrations.yes : Strings.migrations.no } ?? none }
		switch one.subject {
		case .table:
			// All its columns are missing with it.
			guard one.kind == .missing, let columns = project?.migrations.schema?.columns(of: one.table) else { return [] }
			return columns.map { Line(name: $0.name, mine: text($0), theirs: none) }
		case .column(let mine, let theirs):
			let isBoth = mine != nil && theirs != nil
			return [
				Line(name: Strings.migrations.type, mine: mine?.type ?? none, theirs: theirs?.type ?? none, isOther: one.hasOtherType),
				Line(name: "NOT NULL", mine: word(mine?.notNull), theirs: word(theirs?.notNull), isOther: one.hasOtherNull),
				Line(name: "PRIMARY KEY", mine: word(mine?.primaryKey), theirs: word(theirs?.primaryKey), isOther: isBoth && mine?.primaryKey != theirs?.primaryKey),
				Line(name: "DEFAULT", mine: one.defaultByMigrations ?? none, theirs: one.defaultInDatabase ?? none, isOther: one.hasOtherDefault),
			]
		case .index(let mine, let theirs):
			func text(_ index: TableStructure.Index?) -> String { index.map { $0.kind.rawValue + " (" + $0.columns.joined(separator: ", ") + ")" } ?? none }
			func name(_ index: TableStructure.Index?) -> String { index.map(\.name) ?? none }
			return [
				Line(name: "INDEX", mine: text(mine), theirs: text(theirs), isOther: mine != nil && theirs != nil),
				Line(name: Strings.common.name, mine: name(mine), theirs: name(theirs)),
			]
		case .key(let mine, let theirs):
			return [Line(name: "REFERENCES", mine: text(mine), theirs: text(theirs), isOther: mine != nil && theirs != nil)]
		}
	}

	// MARK: Actions

	private var document: DocumentWindow? { (NSApp.delegate as? AppDelegate)?.documents.last { $0.project === project } }

	@objc private func openRow(_ sender: Any?) {
		guard rows.indices.contains(table.clickedRow), case .difference(let one) = rows[table.clickedRow] else { return }
		if one.kind == .extra || isOnlyInDatabase(one) { showInDatabase(sender) } else { openMigration(sender) }
	}

	@objc private func openMigration(_ sender: Any?) {
		guard let one = selected, one.kind != .extra else { return }
		if case .index(let mine?, _) = one.subject { project?.migrations.show(mine, of: one.table, from: document); return }
		project?.migrations.show(one.table, column: one.columns.first, from: document)
	}

	@objc private func showInDatabase(_ sender: Any?) {
		guard let project, let target, let one = selected, let document else { return }
		document.shell.window.makeKeyAndOrderFront(nil)
		document.shell.show(rightSection: 0)
		// The database may write its name in other letters.
		let session = project.databases.openSession(for: target)
		Task {
			let table = try? await session?.tables().first { $0.displayName.caseInsensitiveCompare(one.table.displayName) == .orderedSame }
			project.databaseBrowser.reveal(table ?? one.table, column: one.databaseColumn, in: target)
		}
	}

#if DEBUG
	/// Whether the row is the first of its kind.
	var rowsForSnapshot: [(text: String, isFirst: Bool)] {
		rows.indices.map { at in
			switch rows[at] {
			case .title(let kind, let count): (Self.title(kind) + " \(count)", false)
			case .difference(let one): ("  " + Self.name(one) + " " + Self.what(one), { if case .title = rows[at - 1] { true } else { false } }())
			}
		}
	}
#endif
}

private extension SchemaDifference {
	var isOfIndex: Bool { if case .index = subject { true } else { false } }

	var databaseColumn: String? {
		switch subject {
		case .table: nil
		case .column(_, let theirs): theirs?.name
		case .key(_, let theirs): theirs?.columns.first
		case .index(_, let theirs): theirs?.columns.first { $0 != TableStructure.Index.expression }
		}
	}
}

extension DocumentWindow {
	/// Database › Migrations › Compare with Database, with the chosen connection.
	@objc func compareMigrations(_ sender: Any?) {
		guard let project else { return }
		let target = project.hasTableDatabase ? project.chosenDatabase : nil
		if let shown = project.comparisonWindow { return shown.show(target) }
		let window = SchemaComparisonWindow(target, project: project)
		project.comparisonWindow = window
		window.show()
	}
}
