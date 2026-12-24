import AppKit
import MinorUI

/// Open Quickly (⇧⌘O): a floating panel over the project window with a search field and the
/// best matches. Typing filters (fuzzy), ↑/↓ choose, Return opens, ⌥Return opens in the split
/// editor, Esc or a click elsewhere closes. Files: `name:42` opens at line 42. The same panel
/// lists recent files, symbols (Go to Symbol) and menu commands (Find Action), Search Everywhere also
/// lines of files with the text. Symbols and lines show the code around them. It can be dragged by
/// any empty place and opens where it was left, relative to the project window.
@MainActor
final class QuickOpenPanel: NSPanel, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
	enum Mode { case files, recentFiles, symbols, services, actions, everything }

	/// Where a result list comes from, so Search Everywhere can keep them apart while they arrive.
	private enum Source: Int, CaseIterable {
		case files, symbols, actions, text

		var title: String {
			switch self {
			case .files: Strings.quickOpen.filterFiles
			case .symbols: Strings.quickOpen.filterSymbols
			case .actions: Strings.quickOpen.filterActions
			case .text: Strings.quickOpen.filterText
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
		/// Shown at the right: the shortcut of a command, else the kind of result in the All tab of Search Everywhere.
		var note = ""
		/// How well the query matched, on the scale of `FuzzyQuery`. All of Search Everywhere ranks by it.
		var score = 0
		/// The code to show under the title.
		var place: Place?
		let choose: @MainActor (_ split: DocumentWindow?) -> Void
	}

	/// Where the code shown with a result is.
	struct Place: Hashable, Sendable {
		enum Position: Hashable, Sendable { case line(Int), offset(Int) }
		let url: URL
		let position: Position
		let highlight: String
	}

	private let project: Project
	private weak var owner: DocumentWindow?
	private let field = NSTextField()
	private let table = NSTableView()
	private let scroll = NSScrollView()
	private let empty = NSTextField(labelWithString: "")
	/// Search Everywhere: All, Files, Symbols, Actions.
	private let filters = NSSegmentedControl()
	private var results: [Row] = []
	private var line: Int?
	private var generation = 0
	/// Code of results shown so far, for the current text.
	private var excerpts: [Place: CodeExcerpt] = [:]
	private var textSearch: Task<Void, Never>?
	/// Cancelled by the next letter: what still waits in the queues of the indexes is skipped.
	private var typed = CancelToken()
	/// The user chose another row than the first one, results that still arrive keep it chosen.
	private var hasChosen = false
	/// Find Action: the enabled menu commands, read while the project window is still key.
	private var actions: [(item: NSMenuItem, path: String)] = []
	private static let rowHeight: CGFloat = 24
	/// A row with the code around the result.
	private static let codeRowHeight: CGFloat = 80
	private static let maxListHeight: CGFloat = 18 * rowHeight
	private static let footerHeight: CGFloat = 26
	/// What the inset style of a table leaves above and below the rows.
	private static let listMargin: CGFloat = 10
	/// How far from its usual place the user dragged the panel, as "{x, y}".
	private static let offsetKey = "QuickOpenOffset"
	/// The height above the results.
	private var headerHeight: CGFloat { 10 + field.fittingSize.height + (mode == .everything ? 8 + filters.fittingSize.height : 0) + 9 }

	let mode: Mode

	init(project: Project, owner: DocumentWindow, mode: Mode = .files) {
		self.project = project
		self.owner = owner
		self.mode = mode
		super.init(contentRect: NSRect(x: 0, y: 0, width: 620, height: 60),
		           styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: true)
		titleVisibility = .hidden
		titlebarAppearsTransparent = true
		isMovableByWindowBackground = true
		hidesOnDeactivate = true
		becomesKeyOnlyIfNeeded = false
		for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { standardWindowButton(button)?.isHidden = true }
		setAccessibilityLabel(title(for: mode))
		if mode == .actions || mode == .everything { actions = Self.menuCommands() }

		let background = NSVisualEffectView()
		background.material = .menu
		background.state = .active
		contentView = background

		field.placeholderString = mode == .everything ? Strings.quickOpen.placeholder : title(for: mode)
		field.font = .systemFont(ofSize: 14)
		field.isBordered = false
		field.drawsBackground = false
		field.focusRingType = .none
		field.delegate = self
		field.cell?.isScrollable = true
		let glass = NSImageView(image: .symbol("magnifyingglass", nil))
		glass.contentTintColor = .secondaryLabelColor
		field.setAccessibilityLabel(mode == .files || mode == .recentFiles ? Strings.quickOpen.fileName : title(for: mode))

		let column = NSTableColumn(identifier: .init("file"))
		table.addTableColumn(column)
		table.headerView = nil
		table.rowHeight = Self.rowHeight
		table.style = .inset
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
		let lines = [NSBox(), NSBox()]
		for line in lines { line.boxType = .separator }
		let hints = NSTextField(labelWithString: hintText)
		hints.font = MinorMetrics.detailFont
		hints.textColor = .secondaryLabelColor
		hints.lineBreakMode = .byTruncatingTail
		hints.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		for v in [glass, field, filters, scroll, empty, hints] + lines as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			background.addSubview(v)
		}
		NSLayoutConstraint.activate([
			field.topAnchor.constraint(equalTo: background.topAnchor, constant: 10),
			glass.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 14),
			glass.centerYAnchor.constraint(equalTo: field.centerYAnchor),
			field.leadingAnchor.constraint(equalTo: glass.trailingAnchor, constant: 6),
			field.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -12),
			filters.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 8),
			filters.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 14),
			lines[0].topAnchor.constraint(equalTo: background.topAnchor, constant: headerHeight - 1),
			lines[1].bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -Self.footerHeight),
			scroll.topAnchor.constraint(equalTo: background.topAnchor, constant: headerHeight),
			scroll.leadingAnchor.constraint(equalTo: background.leadingAnchor),
			scroll.trailingAnchor.constraint(equalTo: background.trailingAnchor),
			scroll.bottomAnchor.constraint(equalTo: lines[1].topAnchor),
			hints.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 14),
			hints.trailingAnchor.constraint(lessThanOrEqualTo: background.trailingAnchor, constant: -14),
			hints.centerYAnchor.constraint(equalTo: background.bottomAnchor, constant: -Self.footerHeight / 2),
			empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
			empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
		])
		for line in lines {
			line.leadingAnchor.constraint(equalTo: background.leadingAnchor).isActive = true
			line.trailingAnchor.constraint(equalTo: background.trailingAnchor).isActive = true
		}
		NotificationCenter.default.addObserver(self, selector: #selector(moved(_:)), name: NSWindow.didMoveNotification, object: self)
		search()
	}

	/// The keys that work here, in the footer.
	private var hintText: String {
		var hints = ["↩ " + Strings.quickOpen.hintOpen]
		if mode != .actions { hints.append("⌥↩ " + Strings.quickOpen.hintSplit) }
		if mode == .everything { hints.append("⇥ " + Strings.quickOpen.hintFilter) }
		return (hints + ["esc " + Strings.menu.close]).joined(separator: "     ")
	}

	private func title(for mode: Mode) -> String {
		switch mode {
		case .files: Strings.quickOpen.openQuickly
		case .recentFiles: Strings.quickOpen.recentFiles
		case .symbols: Strings.quickOpen.goToSymbol
		case .services: Strings.quickOpen.netteServices
		case .actions: Strings.quickOpen.findAction
		case .everything: Strings.quickOpen.searchEverywhere
		}
	}

	/// Shows the panel near the top of the project window, or where it was dragged to.
	func show(over window: NSWindow) {
		let width = min(640, window.frame.width - 40)
		let offset = UserDefaults.standard.string(forKey: Self.offsetKey).map(NSPointFromString) ?? .zero
		setFrame(Self.place(NSSize(width: width, height: frame.height), over: window.frame, offset: offset,
		                    tallest: headerHeight + Self.maxListHeight + 2 * Self.listMargin + Self.footerHeight,
		                    screen: window.screen?.visibleFrame), display: false)
		window.addChildWindow(self, ordered: .above)
		makeKeyAndOrderFront(nil)
		makeFirstResponder(field)
	}

	/// The frame `offset` from the usual place, moved so that the panel fits on the screen also when it
	/// is `tallest`. It grows down.
	static func place(_ size: NSSize, over window: NSRect, offset: NSPoint, tallest: CGFloat, screen: NSRect?) -> NSRect {
		var x = window.midX - size.width / 2 + offset.x, top = window.maxY - 120 + offset.y
		if let screen {
			x = max(screen.minX, min(x, screen.maxX - size.width))
			top = min(screen.maxY, max(top, min(screen.maxY, screen.minY + tallest)))
		}
		return NSRect(x: x, y: top - size.height, width: size.width, height: size.height)
	}

	/// Keeps the place the user dragged the panel to. Near the usual one it returns there.
	@objc private func moved(_ note: Notification) {
		guard let parent, NSEvent.pressedMouseButtons & 1 != 0 else { return }
		let offset = NSPoint(x: frame.midX - parent.frame.midX, y: frame.maxY - (parent.frame.maxY - 120))
		if hypot(offset.x, offset.y) < 12 {
			UserDefaults.standard.removeObject(forKey: Self.offsetKey)
		} else {
			UserDefaults.standard.set(NSStringFromPoint(offset), forKey: Self.offsetKey)
		}
	}

	override var canBecomeKey: Bool { true }

	override func resignKey() {
		super.resignKey()
		close()
	}

	override func close() {
		textSearch?.cancel()
		typed.cancel()
		parent?.removeChildWindow(self)
		super.close()
	}

	override func cancelOperation(_ sender: Any?) { close() }

	// MARK: Search

	func controlTextDidChange(_ obj: Notification) { search() }

	private func search() {
		let text = field.stringValue.trimmingCharacters(in: .whitespaces)
		generation += 1
		hasChosen = false
		excerpts = [:]
		textSearch?.cancel()
		typed.cancel()
		typed = CancelToken()
		switch mode {
		case .files, .recentFiles: searchFiles(text)
		case .symbols: searchSymbols(text)
		case .services: searchServices(text)
		case .actions: show(searchActions(text), empty: text.isEmpty ? Strings.quickOpen.typeToSearch : Strings.quickOpen.noMatches)
		case .everything:
			sections = [:]
			searchFiles(text)
			searchSymbols(text)
			searchText(text)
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
		let gen = generation, index = project.paths, q = text, typed = typed
		let current = owner?.url.flatMap { index.relative($0.standardizedFileURL.path) }
		let recent = project.recentFiles.filter { $0 != current }, recentOnly = mode == .recentFiles
		index.whenReady {
			guard !typed.isCancelled else { return }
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

	/// Lines of the project's files with the text, those of files being edited from the editor.
	private func searchText(_ query: String) {
		textSearch = nil
		guard query.count > 1 else { return }
		let gen = generation, root = project.url, paths = project.paths
		var options = FileSearchOptions(query: query)
		options.maxMatches = 300
		options.folders = project.paths.scope.folders
		var edited: [FileSearchResult] = []
		for doc in FileDocument.all where doc.isEdited {
			guard let url = doc.url, let path = project.paths.relative(url.standardizedFileURL.path), !path.isEmpty else { continue }
			options.skip.append(path)
			if let found = try? FindInFiles.search(doc.text.rope, path: path, query: FindQuery(text: query, regex: false, caseSensitive: false, wholeWord: false)) {
				edited.append(found)
			}
		}
		let local = edited, settings = options
		textSearch = Task { [weak self] in
			// Not for every letter of a word being typed.
			guard (try? await Task.sleep(for: .milliseconds(200))) != nil else { return }
			let (stream, feed) = AsyncStream.makeStream(of: FileSearchResult.self)
			_ = try? await FileSearcher.search(root: root, settings, paths: paths) { feed.yield($0) }
			feed.finish()
			var found = local
			for await result in stream { found.append(result) }
			guard let self, gen == generation, !Task.isCancelled else { return }
			textSearch = nil
			found.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
			show(found.flatMap { file in file.lines.map { self.textRow(file.path, $0.line, query) } }, empty: "", from: .text)
		}
	}

	private func textRow(_ path: String, _ line: Int, _ query: String) -> Row {
		let url = project.url.appendingPathComponent(path)
		return Row(title: url.lastPathComponent + ":" + String(line + 1), detail: (path as NSString).deletingLastPathComponent,
		           icon: .file(url.lastPathComponent), matched: "", place: Place(url: url, position: .line(line), highlight: query)) { [weak owner] split in
			if split == nil { owner?.recordJump() }
			(NSApp.delegate as? AppDelegate)?.open(url, line: line, inSplitOf: split)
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
		withPHPIndex(gen) { [weak self] in self?.searchSymbols(query, generation: gen) }
	}

	/// The index starts with the first PHP file opened, or here when the project has one.
	private func withPHPIndex(_ gen: Int, _ body: @escaping @MainActor () -> Void) {
		if project.php != nil { return body() }
		let paths = project.paths
		paths.whenReady { [weak self] in
			let hasPHP = paths.trackedFiles().contains(where: PHPAutoload.isPHP)
			DispatchQueue.main.async { [weak self] in
				guard let self, gen == generation else { return }
				if hasPHP { project.startPHPIndex() }
				body()
			}
		}
	}

	private func searchSymbols(_ query: String, generation gen: Int) {
		let indexer = project.php, services = project.languageServers, root = project.url, typed = typed
		Task { [weak self] in
			// After the first indexing, which may still run.
			async let php = withCheckedContinuation { (done: CheckedContinuation<[PHPSymbolSearch.Match], Never>) in
				guard let indexer else { return done.resume(returning: []) }
				indexer.whenIdle { done.resume(returning: typed.isCancelled ? [] : PHPSymbolSearch.search(query, in: indexer.index)) }
			}
			let go = await services.workspaceSymbols(query)
			let found = await php
			guard let self, gen == generation else { return }
			let member = query.components(separatedBy: "::").last ?? query
			var rows: [(score: Int, row: Row)] = found.map { match in
				let url = match.path.hasPrefix("/") ? URL(fileURLWithPath: match.path) : root.appendingPathComponent(match.path)
				let range = Int(match.nameRange.lowerBound)..<Int(match.nameRange.upperBound)
				let row = Row(title: match.name, detail: Self.detail(match.container, url, root), icon: .symbol(Self.icon(match.kind)),
				              matched: member, score: match.score, place: Place(url: url, position: .offset(range.lowerBound), highlight: match.name)) { [weak owner] split in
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
				              matched: member, score: score, place: Place(url: url, position: .line(line), highlight: symbol.name)) { [weak owner] split in
					if split == nil { owner?.recordJump() }
					(NSApp.delegate as? AppDelegate)?.open(url, line: line, inSplitOf: split)
				}
				rows.append((score, row))
			}
			rows.sort { $0.score > $1.score }
			show(rows.prefix(200).map(\.row), empty: Strings.quickOpen.noMatches, from: .symbols)
		}
	}

	/// Services of the Nette application by name or class. All of them without a query.
	private func searchServices(_ query: String) {
		let gen = generation
		withPHPIndex(gen) { [weak self] in self?.searchServices(query, generation: gen) }
	}

	private func searchServices(_ query: String, generation gen: Int) {
		let root = project.url
		Task { [weak self, project] in
			let services = await project.netteServices()?.services ?? []
			guard let self, gen == generation else { return }
			let fuzzy = FuzzyQuery(query)
			let rows = services.compactMap { service -> (score: Int, row: Row)? in
				let short = service.type.map(PHPDefinition.short) ?? ""
				let title = service.isNamed ? service.name : short
				guard !title.isEmpty, let target = project.target(of: service) else { return nil }
				let scores = [title, short].compactMap { query.isEmpty ? 0 : fuzzy.score(FuzzyPath($0)) }
				guard let score = scores.max() else { return nil }
				return (score, Row(title: title, detail: Self.detail(service.isNamed ? short : "", target.file, root), icon: .symbol("shippingbox"), matched: query, score: score,
				                   place: Place(url: target.file, position: .offset(target.range.lowerBound), highlight: "")) { [weak owner] split in
					if split == nil { owner?.recordJump() }
					(NSApp.delegate as? AppDelegate)?.open(target.file, range: target.range, inSplitOf: split)
				})
			}.sorted { $0.score == $1.score ? $0.row.title.localizedStandardCompare($1.row.title) == .orderedAscending : $0.score > $1.score }
			show(rows.prefix(500).map(\.row), empty: services.isEmpty ? Strings.quickOpen.noServices : Strings.quickOpen.noMatches)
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
			let row = Row(title: item.title, detail: path, icon: .symbol("command"),
			              matched: query, note: shortcut, score: score) { [weak owner] _ in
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
				if row.note.isEmpty { row.note = source.title }
				return row
			}
		}
		let list = filter.map { Array((sections[$0] ?? []).prefix(100)) } ?? Self.mix(Self.blend([Source.files, .symbols, .actions].map { tagged($0, 12) }, query: field.stringValue), Self.firstPerFile(tagged(.text, 300)), query: field.stringValue)
		show(list, empty: field.stringValue.isEmpty ? Strings.quickOpen.typeToSearch : textSearch != nil ? Strings.findInFiles.searching : Strings.quickOpen.noMatches)
	}

	/// The All tab: names with the text itself, then a few lines with it, then names that only
	/// have its letters in this order.
	static func mix(_ names: [Row], _ lines: [Row], query: String) -> [Row] {
		let text = query.trimmingCharacters(in: .whitespaces)
		guard !text.isEmpty, !lines.isEmpty else { return names }
		func isExact(_ row: Row) -> Bool { row.title.localizedCaseInsensitiveContains(text) }
		return names.filter(isExact) + lines.prefix(5) + names.filter { !isExact($0) }
	}

	/// One line of every file, for more variety among a few.
	private static func firstPerFile(_ rows: [Row]) -> [Row] {
		var seen = Set<URL>()
		return rows.filter { row in row.place.map { seen.insert($0.url).inserted } ?? true }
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

	private static func height(_ row: Row) -> CGFloat { row.place == nil ? rowHeight : codeRowHeight }

	func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { Self.height(results[row]) }

	/// Reads the code of a row that came into view. A file being edited has it in the editor.
	private func loadExcerpt(_ place: Place) {
		let gen = generation, edited = FileDocument.document(for: place.url)?.text.rope.string
		Task { [weak self] in
			let excerpt = await Task.detached(priority: .userInitiated) { () -> CodeExcerpt? in
				guard let text = edited ?? BoundedRead.data(place.url, limit: 20 << 20).map({ TextFile.load($0).text }) else { return nil }
				let line = switch place.position {
				case .line(let line): line
				case .offset(let offset): CodeExcerpt.line(at: offset, in: text)
				}
				return CodeExcerpt(text, line: line, highlight: place.highlight)
			}.value
			guard let self, let excerpt, gen == generation else { return }
			excerpts[place] = excerpt
			for row in results.indices where results[row].place == place {
				(table.view(atColumn: 0, row: row, makeIfNecessary: false) as? QuickOpenCell)?.show(excerpt, highlight: place.highlight)
			}
		}
	}

	private func cycleFilter(_ delta: Int) {
		let count = filters.segmentCount
		filters.selectedSegment = (filters.selectedSegment + delta + count) % count
		filterChanged(nil)
	}

	private func show(_ found: [Row], empty message: String) {
		let chosen = hasChosen && results.indices.contains(table.selectedRow) ? results[table.selectedRow] : nil
		results = found
		table.reloadData()
		if !found.isEmpty {
			let row = chosen.flatMap { old in found.firstIndex { $0.title == old.title && $0.detail == old.detail && $0.place == old.place } } ?? 0
			table.selectRowIndexes([row], byExtendingSelection: false)
			table.scrollRowToVisible(row)
		}
		empty.stringValue = message
		empty.isHidden = !found.isEmpty
		let rows = min(Self.maxListHeight, max(Self.rowHeight, found.prefix(20).reduce(0) { $0 + Self.height($1) }))
		let height = headerHeight + rows + 2 * Self.listMargin + Self.footerHeight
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
		hasChosen = true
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

	func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { QuickOpenRowView() }

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		let cell = tableView.makeView(withIdentifier: .init("QuickOpenCell"), owner: self) as? QuickOpenCell ?? QuickOpenCell()
		cell.identifier = .init("QuickOpenCell")
		cell.show(results[row])
		if let place = results[row].place {
			if let excerpt = excerpts[place] { cell.show(excerpt, highlight: place.highlight) } else { loadExcerpt(place) }
		}
		return cell
	}
}

/// The keyboard stays in the search field, the chosen row is still the one Return opens.
private final class QuickOpenRowView: NSTableRowView {
	override var isEmphasized: Bool {
		get { true }
		set {}
	}
}

/// A row: icon, name with the matched characters in bold, the folder and a note at the right. Under
/// them the code around the result, when it has some.
@MainActor
private final class QuickOpenCell: NSTableCellView {
	private let icon = NSImageView()
	private let name = NSTextField(labelWithString: "")
	private let folder = NSTextField(labelWithString: "")
	private let note = NSTextField(labelWithString: "")
	private let code = CodeBox()

	init() {
		super.init(frame: .zero)
		name.lineBreakMode = .byTruncatingMiddle
		name.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
		folder.lineBreakMode = .byTruncatingMiddle
		folder.font = MinorMetrics.detailFont
		folder.textColor = .secondaryLabelColor
		folder.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		note.font = MinorMetrics.detailFont
		note.textColor = .secondaryLabelColor
		note.setContentCompressionResistancePriority(.required, for: .horizontal)
		for v in [icon, name, folder, note, code] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			addSubview(v)
		}
		NSLayoutConstraint.activate([
			icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
			icon.centerYAnchor.constraint(equalTo: topAnchor, constant: 12),
			icon.widthAnchor.constraint(equalToConstant: 18),
			icon.heightAnchor.constraint(equalToConstant: 18),
			name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
			name.centerYAnchor.constraint(equalTo: topAnchor, constant: 12),
			folder.leadingAnchor.constraint(equalTo: name.trailingAnchor, constant: 8),
			folder.firstBaselineAnchor.constraint(equalTo: name.firstBaselineAnchor),
			folder.trailingAnchor.constraint(lessThanOrEqualTo: note.leadingAnchor, constant: -12),
			note.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
			note.firstBaselineAnchor.constraint(equalTo: name.firstBaselineAnchor),
			code.topAnchor.constraint(equalTo: topAnchor, constant: 25),
			code.leadingAnchor.constraint(equalTo: name.leadingAnchor),
			code.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
			code.heightAnchor.constraint(equalToConstant: 50),
		])
		imageView = icon
		textField = name
	}

	required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

	func show(_ row: QuickOpenPanel.Row) {
		switch row.icon {
		case .file(let name): FileIcon.show(name, in: icon, pointSize: 13)
		case .symbol(let name):
			icon.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
				.withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
			icon.contentTintColor = .secondaryLabelColor
		}
		let base = MinorMetrics.list.font
		let text = NSMutableAttributedString(string: row.title, attributes: [.font: base])
		let bold = MinorMetrics.list.boldFont
		let bytes = Array(row.title.utf8)
		for p in PathIndex.positions(of: row.matched, in: row.title) where p < bytes.count {
			// Byte offset → UTF-16 offset of that character.
			let start = String(decoding: bytes[0..<p], as: UTF8.self).utf16.count
			guard start < text.length else { continue }
			text.addAttribute(.font, value: bold, range: NSRange(location: start, length: 1))
		}
		name.attributedStringValue = text
		folder.stringValue = row.detail
		note.stringValue = row.note
		code.isHidden = row.place == nil
		code.label.stringValue = ""
		setAccessibilityLabel(row.detail.isEmpty ? row.title : row.title + ", " + row.detail)
	}

	func show(_ excerpt: CodeExcerpt, highlight: String) {
		code.label.attributedStringValue = CodeBox.text(excerpt, highlight: highlight)
		setAccessibilityHelp(excerpt.lines.map(\.text).joined(separator: "\n"))
	}
}

/// Code on the background of the editor, readable also in the chosen row.
@MainActor
private final class CodeBox: NSView {
	let label = NSTextField(labelWithString: "")

	init() {
		super.init(frame: .zero)
		wantsLayer = true
		layer?.cornerRadius = 4
		label.maximumNumberOfLines = 3
		label.lineBreakMode = .byClipping
		label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		label.translatesAutoresizingMaskIntoConstraints = false
		addSubview(label)
		NSLayoutConstraint.activate([
			label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
			label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
			label.centerYAnchor.constraint(equalTo: centerYAnchor),
		])
	}

	required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

	override var wantsUpdateLayer: Bool { true }

	override func updateLayer() {
		effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = NSColor.textBackgroundColor.withAlphaComponent(0.85).cgColor }
	}

	/// The lines with their numbers, the found one in full colour with `highlight` marked.
	static func text(_ excerpt: CodeExcerpt, highlight: String) -> NSAttributedString {
		let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
		let style = NSMutableParagraphStyle()
		style.lineBreakMode = .byTruncatingTail
		let width = String((excerpt.lines.last?.number ?? 0) + 1).count
		let result = NSMutableAttributedString()
		for line in excerpt.lines {
			let number = String(line.number + 1)
			let isFound = line.number == excerpt.line
			result.append(NSAttributedString(string: String(repeating: " ", count: width - number.count) + number + "  ",
			                                 attributes: [.foregroundColor: isFound ? NSColor.secondaryLabelColor : .tertiaryLabelColor]))
			let text = NSMutableAttributedString(string: line.text, attributes: [.foregroundColor: isFound ? NSColor.labelColor : .secondaryLabelColor])
			let range = (line.text as NSString).range(of: highlight, options: .caseInsensitive)
			if isFound, range.location != NSNotFound {
				text.addAttributes([.backgroundColor: NSColor.findHighlightColor.withAlphaComponent(0.6), .foregroundColor: NSColor.black], range: range)
			}
			result.append(text)
			if line != excerpt.lines.last { result.append(NSAttributedString(string: "\n")) }
		}
		result.addAttributes([.font: font, .paragraphStyle: style], range: NSRange(location: 0, length: result.length))
		return result
	}
}
