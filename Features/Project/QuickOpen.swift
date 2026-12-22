import AppKit
import MinorUI

/// Open Quickly (⇧⌘O): a floating panel over the project window with a search field and the
/// best matches. Typing filters (fuzzy), ↑/↓ choose, Return opens, ⌥Return opens in the split
/// editor, Esc or a click elsewhere closes. Files: `name:42` opens at line 42. The same panel
/// lists recent files, symbols (Go to Symbol) and menu commands (Find Action).
@MainActor
final class QuickOpenPanel: NSPanel, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
	enum Mode { case files, recentFiles, symbols, actions, everything }

	/// Where a result list comes from, so Search Everywhere can keep the three apart while they arrive.
	private enum Source: Int, CaseIterable {
		case files, symbols, actions

		var title: String {
			switch self {
			case .files: Strings.quickOpen.filterFiles
			case .symbols: Strings.quickOpen.filterSymbols
			case .actions: Strings.quickOpen.filterActions
			}
		}
	}

	/// One result: an icon, a title with the matched characters in bold and a detail line.
	struct Row {
		enum Icon { case file(String), symbol(String) }
		let title: String
		let detail: String
		let icon: Icon
		/// What the query matched, for the bold characters of the title.
		let matched: String
		/// Search Everywhere: the kind of result, shown at the right.
		var category = ""
		/// How well the query matched, on the scale of `FuzzyQuery`. All of Search Everywhere ranks by it.
		var score = 0
		let choose: @MainActor (_ split: DocumentWindow?) -> Void
	}

	private let project: Project
	private weak var owner: DocumentWindow?
	private let field = NSSearchField()
	private let table = NSTableView()
	private let scroll = NSScrollView()
	private let empty = NSTextField(labelWithString: "")
	/// Search Everywhere: All, Files, Symbols, Actions.
	private let filters = NSSegmentedControl()
	private var results: [Row] = []
	private var line: Int?
	private var generation = 0
	/// Find Action: the enabled menu commands, read while the project window is still key.
	private var actions: [(item: NSMenuItem, path: String)] = []
	private static let rowHeight = MinorMetrics.twoLineList.rowHeight
	private static let maxRows = 10

	let mode: Mode

	init(project: Project, owner: DocumentWindow, mode: Mode = .files) {
		self.project = project
		self.owner = owner
		self.mode = mode
		super.init(contentRect: NSRect(x: 0, y: 0, width: 620, height: 60),
		           styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: true)
		titleVisibility = .hidden
		titlebarAppearsTransparent = true
		isMovable = false
		hidesOnDeactivate = true
		becomesKeyOnlyIfNeeded = false
		for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { standardWindowButton(button)?.isHidden = true }
		setAccessibilityLabel(title(for: mode))
		if mode == .actions || mode == .everything { actions = Self.menuCommands() }

		let background = NSVisualEffectView()
		background.material = .menu
		background.state = .active
		contentView = background

		field.placeholderString = title(for: mode)
		field.font = .systemFont(ofSize: 18)
		field.focusRingType = .none
		field.delegate = self
		field.sendsSearchStringImmediately = true
		field.setAccessibilityLabel(mode == .files || mode == .recentFiles ? Strings.quickOpen.fileName : title(for: mode))

		let column = NSTableColumn(identifier: .init("file"))
		table.addTableColumn(column)
		table.headerView = nil
		table.rowHeight = Self.rowHeight
		table.style = .plain
		table.backgroundColor = .clear
		table.intercellSpacing = .zero
		table.dataSource = self
		table.delegate = self
		table.target = self
		table.doubleAction = #selector(openSelected(_:))
		table.setAccessibilityLabel(mode == .files || mode == .recentFiles ? Strings.quickOpen.matchingFiles : Strings.quickOpen.results)
		scroll.documentView = table
		scroll.drawsBackground = false
		scroll.hasVerticalScroller = true
		scroll.autohidesScrollers = true

		empty.textColor = .secondaryLabelColor
		empty.alignment = .center

		filters.segmentCount = Source.allCases.count + 1
		for (i, title) in ([Strings.quickOpen.filterAll] + Source.allCases.map(\.title)).enumerated() { filters.setLabel(title, forSegment: i) }
		filters.segmentStyle = .rounded
		filters.controlSize = .small
		filters.selectedSegment = 0
		filters.target = self
		filters.action = #selector(filterChanged(_:))
		filters.isHidden = mode != .everything
		filters.setAccessibilityLabel(Strings.quickOpen.searchEverywhere)
		for v in [field, filters, scroll, empty] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			background.addSubview(v)
		}
		NSLayoutConstraint.activate([
			field.topAnchor.constraint(equalTo: background.topAnchor, constant: 14),
			field.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 14),
			field.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -14),
			filters.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 8),
			filters.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 14),
			scroll.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 6),
			scroll.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -6),
			scroll.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -6),
			empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
			empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
		])
		scroll.topAnchor.constraint(equalTo: (mode == .everything ? filters : field).bottomAnchor, constant: mode == .everything ? 6 : 8).isActive = true
		search()
	}

	private func title(for mode: Mode) -> String {
		switch mode {
		case .files: Strings.quickOpen.openQuickly
		case .recentFiles: Strings.quickOpen.recentFiles
		case .symbols: Strings.quickOpen.goToSymbol
		case .actions: Strings.quickOpen.findAction
		case .everything: Strings.quickOpen.searchEverywhere
		}
	}

	/// Shows the panel near the top of the project window.
	func show(over window: NSWindow) {
		let frame = window.frame
		let width = min(620, frame.width - 40)
		setFrame(NSRect(x: frame.midX - width / 2, y: frame.maxY - 120 - self.frame.height, width: width, height: self.frame.height), display: false)
		window.addChildWindow(self, ordered: .above)
		makeKeyAndOrderFront(nil)
		makeFirstResponder(field)
	}

	override var canBecomeKey: Bool { true }

	override func resignKey() {
		super.resignKey()
		close()
	}

	override func close() {
		parent?.removeChildWindow(self)
		super.close()
	}

	override func cancelOperation(_ sender: Any?) { close() }

	// MARK: Search

	func controlTextDidChange(_ obj: Notification) { search() }

	private func search() {
		let text = field.stringValue.trimmingCharacters(in: .whitespaces)
		generation += 1
		switch mode {
		case .files, .recentFiles: searchFiles(text)
		case .symbols: searchSymbols(text)
		case .actions: show(searchActions(text), empty: text.isEmpty ? Strings.quickOpen.typeToSearch : Strings.quickOpen.noMatches)
		case .everything:
			sections = [:]
			searchFiles(text)
			searchSymbols(text)
			show(searchActions(text), empty: "", from: .actions)
		}
	}

	private func searchFiles(_ query: String) {
		var text = query
		line = nil
		// "name:42" → line 42
		if let colon = text.lastIndex(of: ":"), let n = Int(text[text.index(after: colon)...]), n > 0 {
			line = n - 1
			text = String(text[..<colon])
		}
		let gen = generation, index = project.paths, q = text
		let current = owner?.url.flatMap { index.relative($0.standardizedFileURL.path) }
		let recent = project.recentFiles.filter { $0 != current }, recentOnly = mode == .recentFiles
		index.whenReady {
			var found = index.search(q, recent: recent, limit: 200)
			if recentOnly {
				let set = Set(recent)
				found = found.filter { set.contains($0.path) }
			}
			DispatchQueue.main.async { [weak panel = self] in
				guard let panel, gen == panel.generation else { return }
				panel.show(found.map { panel.fileRow($0.path, query: q, score: $0.score) },
				           empty: q.isEmpty ? Strings.quickOpen.noRecentFiles : Strings.quickOpen.noMatchingFiles, from: .files)
			}
		}
	}

	private func fileRow(_ path: String, query: String, score: Int) -> Row {
		let url = project.url.appendingPathComponent(path)
		let slash = path.lastIndex(of: "/")
		let line = line
		return Row(title: slash.map { String(path[path.index(after: $0)...]) } ?? path,
		           detail: slash.map { String(path[..<$0]) } ?? "", icon: .file(url.lastPathComponent), matched: query, score: score) { [weak owner] split in
			if split == nil { owner?.recordJump() }
			(NSApp.delegate as? AppDelegate)?.open(url, line: line, inSplitOf: split)
		}
	}

	/// PHP from the project's index, Go from gopls when it runs.
	private func searchSymbols(_ query: String) {
		guard !query.isEmpty else { return show([], empty: Strings.quickOpen.typeToSearch, from: .symbols) }
		let gen = generation
		if project.php != nil { return searchSymbols(query, generation: gen) }
		// The index starts with the first PHP file opened, or here when the project has one.
		let paths = project.paths
		paths.whenReady { [weak self] in
			let hasPHP = paths.trackedFiles().contains(where: PHPAutoload.isPHP)
			DispatchQueue.main.async { [weak self] in
				guard let self, gen == generation else { return }
				if hasPHP { project.startPHPIndex() }
				searchSymbols(query, generation: gen)
			}
		}
	}

	private func searchSymbols(_ query: String, generation gen: Int) {
		let indexer = project.php, services = project.languageServers, root = project.url
		Task { [weak self] in
			// After the first indexing, which may still run.
			async let php = withCheckedContinuation { (done: CheckedContinuation<[PHPSymbolSearch.Match], Never>) in
				guard let indexer else { return done.resume(returning: []) }
				indexer.whenIdle { done.resume(returning: PHPSymbolSearch.search(query, in: indexer.index)) }
			}
			let go = await services.workspaceSymbols(query)
			let found = await php
			guard let self, gen == generation else { return }
			let member = query.components(separatedBy: "::").last ?? query
			var rows: [(score: Int, row: Row)] = found.map { match in
				let url = match.path.hasPrefix("/") ? URL(fileURLWithPath: match.path) : root.appendingPathComponent(match.path)
				let range = Int(match.nameRange.lowerBound)..<Int(match.nameRange.upperBound)
				let row = Row(title: match.name, detail: Self.detail(match.container, url, root), icon: .symbol(Self.icon(match.kind)),
				              matched: member, score: match.score) { [weak owner] split in
					if split == nil { owner?.recordJump() }
					(NSApp.delegate as? AppDelegate)?.open(url, range: range, inSplitOf: split)
				}
				return (match.score, row)
			}
			let fuzzy = FuzzyQuery(member)
			for symbol in go.prefix(100) {
				guard let url = symbol.location.url else { continue }
				let line = symbol.location.range.start.line
				let score = fuzzy.score(FuzzyPath(symbol.name)) ?? 0
				let row = Row(title: symbol.name, detail: Self.detail(symbol.container, url, root), icon: .symbol(Self.icon(lsp: symbol.kind)),
				              matched: member, score: score) { [weak owner] split in
					if split == nil { owner?.recordJump() }
					(NSApp.delegate as? AppDelegate)?.open(url, line: line, inSplitOf: split)
				}
				rows.append((score, row))
			}
			rows.sort { $0.score > $1.score }
			show(rows.prefix(200).map(\.row), empty: Strings.quickOpen.noMatches, from: .symbols)
		}
	}

	private static func detail(_ container: String, _ url: URL, _ root: URL) -> String {
		let file = url.path.hasPrefix(root.path + "/") ? String(url.path.dropFirst(root.path.count + 1)) : url.lastPathComponent
		return container.isEmpty ? file : container + " · " + file
	}

	private static func icon(_ kind: PHPSymbol.Kind) -> String {
		switch kind {
		case .classType: "c.square"
		case .interfaceType: "i.square"
		case .traitType: "t.square"
		case .enumType, .enumCase: "e.square"
		case .function: "f.square"
		case .method: "m.square"
		case .property: "p.square"
		case .constant, .classConstant: "k.square"
		}
	}

	/// LSP `SymbolKind`.
	private static func icon(lsp kind: Int) -> String {
		switch kind {
		case 5: "c.square"
		case 6, 9: "m.square"
		case 8, 7: "p.square"
		case 10, 22: "e.square"
		case 11: "i.square"
		case 12: "f.square"
		case 13: "v.square"
		case 14: "k.square"
		case 23: "s.square"
		default: "number.square"
		}
	}

	private func searchActions(_ query: String) -> [Row] {
		let q = FuzzyQuery(query)
		guard !q.isEmpty else { return [] }
		var scratch = FuzzyQuery.Scratch()
		var scored: [(Int, Row)] = []
		for (item, path) in actions {
			guard let action = item.action, let score = q.score(FuzzyPath(item.title), &scratch) else { continue }
			let shortcut = Self.shortcut(item)
			let row = Row(title: item.title, detail: shortcut.isEmpty ? path : path + "   " + shortcut, icon: .symbol("command"),
			              matched: query, score: score) { [weak owner] _ in
				owner?.window.makeKeyAndOrderFront(nil)
				NSApp.sendAction(action, to: item.target, from: item)
			}
			scored.append((score, row))
		}
		return scored.sorted { $0.0 > $1.0 }.prefix(100).map(\.1)
	}

	/// The enabled commands of the main menu with the path of menus leading to them.
	private static func menuCommands() -> [(item: NSMenuItem, path: String)] {
		var found: [(NSMenuItem, String)] = []
		@MainActor func walk(_ menu: NSMenu, _ path: String) {
			menu.update()
			for item in menu.items {
				guard !item.isSeparatorItem, !item.isHidden, !item.title.isEmpty else { continue }
				if let submenu = item.submenu {
					guard submenu !== NSApp.servicesMenu, submenu !== NSApp.windowsMenu else { continue }
					walk(submenu, path.isEmpty ? item.title : path + " › " + item.title)
				} else if item.action != nil, item.isEnabled, !item.isAlternate {
					found.append((item, path))
				}
			}
		}
		if let main = NSApp.mainMenu { walk(main, "") }
		return found
	}

	private static func shortcut(_ item: NSMenuItem) -> String {
		guard !item.keyEquivalent.isEmpty else { return "" }
		let flags = item.keyEquivalentModifierMask
		var text = ""
		if flags.contains(.control) { text += "⌃" }
		if flags.contains(.option) { text += "⌥" }
		if flags.contains(.shift) { text += "⇧" }
		if flags.contains(.command) { text += "⌘" }
		return text + item.keyEquivalent.uppercased()
	}

	/// What each source found for the current text (Search Everywhere only).
	private var sections: [Source: [Row]] = [:]

	/// Shows what one source found. Search Everywhere lists files, then symbols, then actions, each cut short.
	private func show(_ found: [Row], empty message: String, from source: Source) {
		guard mode == .everything else { return show(found, empty: message) }
		sections[source] = found
		showSections()
	}

	/// The tab chosen in Search Everywhere: nil for All.
	private var filter: Source? {
		filters.selectedSegment > 0 ? Source(rawValue: filters.selectedSegment - 1) : nil
	}

	/// All lists a few results of every source, a tab all of its source.
	private func showSections() {
		func tagged(_ source: Source, _ limit: Int) -> [Row] {
			(sections[source] ?? []).prefix(limit).map { row in
				var row = row
				row.category = source.title
				return row
			}
		}
		let list = filter.map { tagged($0, 100) } ?? Self.blend(Source.allCases.map { tagged($0, 12) }, query: field.stringValue)
		show(list, empty: field.stringValue.isEmpty ? Strings.quickOpen.typeToSearch : Strings.quickOpen.noMatches)
	}

	/// The best results of all sources in one list. Every source scores with `FuzzyQuery`, so the score is
	/// divided by what the query itself would score (a perfect match is about 1) and long and short queries
	/// compare alike. Ties go to the shorter title, then to files before symbols before actions.
	static func blend(_ groups: [[Row]], query: String, limit: Int = 20) -> [Row] {
		let text = query.trimmingCharacters(in: .whitespaces)
		// Without a query there is no match to rank: recent files keep their order.
		if text.isEmpty { return Array(groups.flatMap { $0 }.prefix(limit)) }
		let best = Double(max(1, FuzzyQuery(text).score(FuzzyPath(text)) ?? 1))
		let ranked = groups.enumerated().flatMap { order, rows in
			rows.map { (quality: min(1, Double($0.score) / best), order: order, row: $0) }
		}
		return ranked.sorted {
			if $0.quality != $1.quality { return $0.quality > $1.quality }
			if $0.row.title.count != $1.row.title.count { return $0.row.title.count < $1.row.title.count }
			return $0.order < $1.order
		}.prefix(limit).map(\.row)
	}

	@objc private func filterChanged(_ sender: Any?) {
		showSections()
		makeFirstResponder(field)
	}

	private func cycleFilter(_ delta: Int) {
		let count = filters.segmentCount
		filters.selectedSegment = (filters.selectedSegment + delta + count) % count
		filterChanged(nil)
	}

	private func show(_ found: [Row], empty message: String) {
		results = found
		table.reloadData()
		if !found.isEmpty {
			table.selectRowIndexes([0], byExtendingSelection: false)
			table.scrollRowToVisible(0)
		}
		empty.stringValue = message
		empty.isHidden = !found.isEmpty
		let rows = CGFloat(min(max(found.count, 1), Self.maxRows))
		let filtersHeight = mode == .everything ? filters.fittingSize.height + 6 : 0
		let height = 14 + field.fittingSize.height + 8 + filtersHeight + rows * Self.rowHeight + 6
		var f = frame
		f.origin.y += f.height - height
		f.size.height = height
		setFrame(f, display: true)
	}

#if DEBUG
	/// Snapshot mode: types a query and lists the shown rows.
	func typeForSnapshot(_ text: String) {
		field.stringValue = text
		search()
	}

	var rowsForSnapshot: [String] { results.map { $0.detail.isEmpty ? $0.title : $0.detail + "/" + $0.title } }
#endif

	// MARK: Keys

	func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
		switch selector {
		case #selector(NSResponder.moveUp(_:)): moveSelection(-1)
		case #selector(NSResponder.moveDown(_:)): moveSelection(1)
		case #selector(NSResponder.insertNewline(_:)): openSelected(nil)
		case #selector(NSResponder.cancelOperation(_:)): close()
		case #selector(NSResponder.insertTab(_:)) where mode == .everything: cycleFilter(1)
		case #selector(NSResponder.insertBacktab(_:)) where mode == .everything: cycleFilter(-1)
		default: return false
		}
		return true
	}

	private func moveSelection(_ delta: Int) {
		guard !results.isEmpty else { return }
		let row = min(max(0, table.selectedRow + delta), results.count - 1)
		table.selectRowIndexes([row], byExtendingSelection: false)
		table.scrollRowToVisible(row)
	}

	@objc private func openSelected(_ sender: Any?) {
		let row = sender == nil ? table.selectedRow : table.clickedRow
		guard results.indices.contains(row) else { return }
		let split = NSApp.currentEvent?.modifierFlags.contains(.option) == true ? owner : nil
		let choose = results[row].choose
		close()
		choose(split)
	}

	// MARK: Table

	func numberOfRows(in tableView: NSTableView) -> Int { results.count }

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		let cell = tableView.makeView(withIdentifier: .init("QuickOpenCell"), owner: self) as? QuickOpenCell ?? QuickOpenCell()
		cell.identifier = .init("QuickOpenCell")
		cell.show(results[row])
		return cell
	}
}

/// A row: file icon, file name with the matched characters in bold, folder below it.
@MainActor
private final class QuickOpenCell: NSTableCellView {
	private let icon = NSImageView()
	private let name = NSTextField(labelWithString: "")
	private let folder = NSTextField(labelWithString: "")
	/// The kind of result at the right (Search Everywhere).
	private let category = NSTextField(labelWithString: "")

	init() {
		super.init(frame: .zero)
		name.lineBreakMode = .byTruncatingMiddle
		folder.lineBreakMode = .byTruncatingMiddle
		folder.font = MinorMetrics.detailFont
		folder.textColor = .secondaryLabelColor
		category.font = MinorMetrics.detailFont
		category.textColor = .tertiaryLabelColor
		category.setContentCompressionResistancePriority(.required, for: .horizontal)
		for v in [icon, name, folder, category] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			addSubview(v)
		}
		NSLayoutConstraint.activate([
			icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
			icon.centerYAnchor.constraint(equalTo: centerYAnchor),
			icon.widthAnchor.constraint(equalToConstant: 24),
			icon.heightAnchor.constraint(equalToConstant: 24),
			name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
			category.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
			category.centerYAnchor.constraint(equalTo: centerYAnchor),
			name.trailingAnchor.constraint(lessThanOrEqualTo: category.leadingAnchor, constant: -8),
			name.topAnchor.constraint(equalTo: topAnchor, constant: 2),
			folder.leadingAnchor.constraint(equalTo: name.leadingAnchor),
			folder.trailingAnchor.constraint(lessThanOrEqualTo: category.leadingAnchor, constant: -8),
			folder.topAnchor.constraint(equalTo: name.bottomAnchor),
		])
		imageView = icon
		textField = name
	}

	required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

	func show(_ row: QuickOpenPanel.Row) {
		switch row.icon {
		case .file(let name): FileIcon.show(name, in: icon, pointSize: 18)
		case .symbol(let name):
			icon.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
				.withSymbolConfiguration(.init(pointSize: 18, weight: .regular))
			icon.contentTintColor = .secondaryLabelColor
		}
		let base = MinorMetrics.twoLineList.font
		let text = NSMutableAttributedString(string: row.title, attributes: [.font: base])
		let bold = MinorMetrics.twoLineList.boldFont
		let bytes = Array(row.title.utf8)
		for p in PathIndex.positions(of: row.matched, in: row.title) where p < bytes.count {
			// Byte offset → UTF-16 offset of that character.
			let start = String(decoding: bytes[0..<p], as: UTF8.self).utf16.count
			guard start < text.length else { continue }
			text.addAttribute(.font, value: bold, range: NSRange(location: start, length: 1))
		}
		name.attributedStringValue = text
		folder.stringValue = row.detail
		category.stringValue = row.category
		setAccessibilityLabel(row.detail.isEmpty ? row.title : row.title + ", " + row.detail)
	}
}
