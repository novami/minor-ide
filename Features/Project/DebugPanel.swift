import AppKit
import MinorUI

/// Debug: a section of the bottom panel with the controls of the session, the frames of the
/// stopped program, their variables and what the program writes.
@MainActor
final class DebugPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuItemValidation {
	let view = PanelContentView()
	private let debugger: Debugger
	private let status = NSTextField(labelWithString: "")
	private let frames = ActionTable()
	private let variables = ResultsOutline()
	private let console: NSTextView
	private let consoleScroll: NSScrollView
	private var resume = NSButton(), steps: [NSButton] = [], stopButton = NSButton()
	private let goroutines = NSPopUpButton()
	private let watchField = NSTextField()
	private var shownGoroutines: [DelveSession.Goroutine] = []
	/// The watches, then the variables.
	private var items: [Item] = []
	private var shown: (watches: [DelveSession.Variable], variables: [DelveSession.Variable]) = ([], [])
	/// What the user opened.
	private var expanded: Set<[String]> = []
	/// The console keeps the end of a long output.
	private static let consoleLimit = 200_000

	private final class Item {
		let variable: DelveSession.Variable
		/// The position among the watches, nil for a variable and for children.
		let watch: Int?
		/// The names from the top, which find the row again after a stop or a new value.
		let path: [String]
		var children: [Item]?
		var isLoading = false
		init(_ variable: DelveSession.Variable, watch: Int? = nil, parent: Item? = nil) {
			self.variable = variable
			self.watch = watch
			path = (parent?.path ?? [watch == nil ? "" : "watch"]) + [variable.name]
		}
	}

	init(debugger: Debugger) {
		self.debugger = debugger
		consoleScroll = NSTextView.scrollableTextView()
		console = consoleScroll.documentView as? NSTextView ?? NSTextView()
		super.init()
		build()
		debugger.onChange = { [weak self] in self?.reload() }
		debugger.onOutput = { [weak self] in self?.append($0) }
		debugger.onClear = { [weak self] in self?.console.string = "" }
		reload()
	}

	private func build() {
		func button(_ symbol: String, _ title: String, _ action: Selector) -> NSButton {
			let button = NSButton(image: NSImage.symbol(symbol, title), target: self, action: action)
			button.bezelStyle = .accessoryBarAction
			button.toolTip = title
			return button
		}
		resume = button("play.fill", Strings.debug.resume, #selector(resumeOrPause(_:)))
		steps = [
			button("arrow.right.to.line", Strings.debug.stepOver, #selector(stepOver(_:))),
			button("arrow.down.to.line", Strings.debug.stepInto, #selector(stepInto(_:))),
			button("arrow.up.to.line", Strings.debug.stepOut, #selector(stepOut(_:))),
		]
		stopButton = button("stop.fill", Strings.debug.stop, #selector(stop(_:)))
		status.textColor = .secondaryLabelColor
		status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		status.lineBreakMode = .byTruncatingTail
		status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		goroutines.controlSize = .small
		goroutines.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		goroutines.bezelStyle = .accessoryBarAction
		goroutines.target = self
		goroutines.action = #selector(goroutinePicked(_:))
		goroutines.setAccessibilityLabel(Strings.debug.goroutine)
		goroutines.toolTip = Strings.debug.goroutine
		goroutines.widthAnchor.constraint(lessThanOrEqualToConstant: 320).isActive = true
		let bar = NSStackView(views: [resume] + steps + [stopButton, goroutines, status])
		bar.spacing = 4
		bar.setCustomSpacing(10, after: stopButton)

		view.bar = bar
		let frame = NSTableColumn(identifier: .init("frame"))
		frame.title = Strings.debug.frames
		frames.addTableColumn(frame)
		frames.dataSource = self
		frames.delegate = self
		frames.target = self
		frames.action = #selector(frameClicked(_:))
		frames.setAccessibilityLabel(Strings.debug.frames)
		for (id, title) in [("name", Strings.common.name), ("value", Strings.debug.value)] {
			let column = NSTableColumn(identifier: .init(id))
			column.title = title
			column.width = id == "name" ? 140 : 220
			variables.addTableColumn(column)
		}
		variables.outlineTableColumn = variables.tableColumns.first
		variables.dataSource = self
		variables.delegate = self
		variables.setAccessibilityLabel(Strings.debug.variables)
		for table in [frames, variables] as [NSTableView] {
			table.style = .plain
			MinorMetrics.list.apply(to: table)
		}
		variables.onDelete = { [weak self] in self?.removeWatch(nil) }
		variables.target = self
		variables.doubleAction = #selector(valueDoubleClicked(_:))
		let menu = NSMenu()
		menu.addItem(withTitle: Strings.debug.changeValue, action: #selector(changeValue(_:)), keyEquivalent: "").target = self
		menu.addItem(withTitle: Strings.debug.evaluateAnyway, action: #selector(evaluateAnyway(_:)), keyEquivalent: "").target = self
		menu.addItem(withTitle: Strings.debug.removeWatch, action: #selector(removeWatch(_:)), keyEquivalent: "").target = self
		variables.menu = menu
		watchField.keepOnOneLine()
		watchField.placeholderString = Strings.debug.addWatch
		watchField.setAccessibilityLabel(Strings.debug.addWatch)
		watchField.controlSize = .small
		watchField.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
		watchField.target = self
		watchField.action = #selector(watchEntered(_:))
		// Only Return adds, not leaving the field.
		watchField.cell?.sendsActionOnEndEditing = false
		console.isEditable = false
		console.isRichText = false
		console.drawsBackground = false
		consoleScroll.drawsBackground = false
		console.setAccessibilityLabel(Strings.debug.output)

		let split = NSSplitView()
		split.isVertical = true
		split.dividerStyle = .thin
		func scrolled(_ table: NSTableView) -> NSScrollView {
			let scroll = NSScrollView()
			scroll.documentView = table
			scroll.hasVerticalScroller = true
			scroll.autohidesScrollers = true
			scroll.drawsBackground = false
			return scroll
		}
		let values = NSView(), list = scrolled(variables)
		for v in [list, watchField] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			values.addSubview(v)
		}
		NSLayoutConstraint.activate([
			list.topAnchor.constraint(equalTo: values.topAnchor),
			list.leadingAnchor.constraint(equalTo: values.leadingAnchor),
			list.trailingAnchor.constraint(equalTo: values.trailingAnchor),
			watchField.topAnchor.constraint(equalTo: list.bottomAnchor, constant: 4),
			watchField.leadingAnchor.constraint(equalTo: values.leadingAnchor, constant: 6),
			watchField.trailingAnchor.constraint(equalTo: values.trailingAnchor, constant: -6),
			watchField.bottomAnchor.constraint(equalTo: values.bottomAnchor, constant: -4),
		])
		for v in [scrolled(frames), values, titled(consoleScroll, Strings.debug.output)] { split.addArrangedSubview(v) }
		split.autosaveName = "DebugPanelSplit"
		for v in split.arrangedSubviews { v.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true }
		// How the width is first shared, a dragged divider is stronger.
		for (v, share) in zip(split.arrangedSubviews, [0.28, 0.4]) {
			let width = v.widthAnchor.constraint(equalTo: split.widthAnchor, multiplier: share)
			width.priority = NSLayoutConstraint.Priority(270)
			width.isActive = true
		}
		for (i, weight) in [Float(260), 250, 249].enumerated() {
			split.setHoldingPriority(NSLayoutConstraint.Priority(weight), forSubviewAt: i)
		}
		split.translatesAutoresizingMaskIntoConstraints = false
		view.addSubview(split)
		NSLayoutConstraint.activate([
			split.topAnchor.constraint(equalTo: view.topAnchor, constant: 6),
			split.leadingAnchor.constraint(equalTo: view.leadingAnchor),
			split.trailingAnchor.constraint(equalTo: view.trailingAnchor),
			split.bottomAnchor.constraint(equalTo: view.bottomAnchor),
		])
	}

	/// The text under a title that looks like the header of the lists next to it.
	private func titled(_ scroll: NSScrollView, _ title: String) -> NSView {
		let area = NSView(), label = NSTextField(labelWithString: title), line = NSBox()
		label.font = frames.tableColumns.first?.headerCell.font
		line.boxType = .separator
		for v in [label, line, scroll] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			area.addSubview(v)
		}
		let height = variables.headerView?.frame.height ?? 28
		NSLayoutConstraint.activate([
			label.centerYAnchor.constraint(equalTo: area.topAnchor, constant: height / 2),
			label.leadingAnchor.constraint(equalTo: area.leadingAnchor, constant: 8),
			label.trailingAnchor.constraint(lessThanOrEqualTo: area.trailingAnchor, constant: -8),
			line.topAnchor.constraint(equalTo: area.topAnchor, constant: height - 1),
			line.leadingAnchor.constraint(equalTo: area.leadingAnchor),
			line.trailingAnchor.constraint(equalTo: area.trailingAnchor),
			scroll.topAnchor.constraint(equalTo: area.topAnchor, constant: height),
			scroll.leadingAnchor.constraint(equalTo: area.leadingAnchor),
			scroll.trailingAnchor.constraint(equalTo: area.trailingAnchor),
			scroll.bottomAnchor.constraint(equalTo: area.bottomAnchor),
		])
		return area
	}

	/// Puts the keyboard focus on the frames.
	func focus() { view.window?.makeFirstResponder(frames) }

	private func reload() {
		let isPaused = if case .paused = debugger.state { true } else { false }
		let title = isPaused ? Strings.debug.resume : Strings.debug.pause
		resume.image = NSImage.symbol(isPaused ? "play.fill" : "pause.fill", title)
		resume.toolTip = title
		resume.isEnabled = isPaused || debugger.canPause
		for button in steps { button.isEnabled = isPaused }
		stopButton.isEnabled = debugger.state != .idle
		let old = status.stringValue
		status.stringValue = debugger.status.isEmpty ? Strings.debug.panelEmpty : debugger.status
		if status.stringValue != old { NSAccessibility.post(element: status, notification: .valueChanged) }
		frames.reloadData()
		if debugger.frames.indices.contains(debugger.selectedFrame) {
			frames.selectRowIndexes([debugger.selectedFrame], byExtendingSelection: false)
		}
		if shownGoroutines != debugger.goroutines {
			shownGoroutines = debugger.goroutines
			goroutines.removeAllItems()
			for goroutine in shownGoroutines {
				// Not by title: two may share one.
				let item = NSMenuItem(title: String(goroutine.name.prefix(200)), action: nil, keyEquivalent: "")
				item.tag = goroutine.id
				goroutines.menu?.addItem(item)
			}
		}
		goroutines.isHidden = shownGoroutines.isEmpty
		if case .paused(let thread) = debugger.state { goroutines.selectItem(withTag: thread) }
		if shown != (debugger.watchValues, debugger.variables) {
			shown = (debugger.watchValues, debugger.variables)
			items = shown.watches.enumerated().map { Item($1, watch: $0) } + shown.variables.map { Item($0) }
			variables.reloadData()
			restoreExpanded(items)
		}
	}

	private func restoreExpanded(_ list: [Item]) {
		for item in list where item.variable.reference > 0 && expanded.contains(item.path) { variables.expandItem(item) }
	}

	private func append(_ text: String) {
		guard let storage = console.textStorage else { return }
		storage.append(NSAttributedString(string: text, attributes: [
			.font: NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
			.foregroundColor: NSColor.textColor,
		]))
		let extra = storage.length - Self.consoleLimit
		if extra > 0 {
			storage.deleteCharacters(in: (storage.string as NSString).rangeOfComposedCharacterSequences(for: NSRange(location: 0, length: extra)))
		}
		console.scrollToEndOfDocument(nil)
	}

	@objc private func resumeOrPause(_ sender: Any?) {
		if debugger.state == .running { debugger.pause() } else { debugger.step(.resume) }
	}

	@objc private func stepOver(_ sender: Any?) { debugger.step(.over) }
	@objc private func stepInto(_ sender: Any?) { debugger.step(.into) }
	@objc private func stepOut(_ sender: Any?) { debugger.step(.out) }
	@objc private func stop(_ sender: Any?) { debugger.stop() }

	@objc private func goroutinePicked(_ sender: Any?) {
		if let item = goroutines.selectedItem { debugger.select(goroutine: item.tag) }
	}

	@objc private func watchEntered(_ sender: Any?) {
		debugger.addWatch(watchField.stringValue)
		watchField.stringValue = ""
	}

	/// The row of the context menu, else the selected one.
	private var targetWatch: Int? {
		let row = variables.clickedRow >= 0 ? variables.clickedRow : variables.selectedRow
		return (variables.item(atRow: row) as? Item)?.watch
	}

	@objc private func removeWatch(_ sender: Any?) {
		if let targetWatch { debugger.removeWatch(at: targetWatch) }
	}

	func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
		switch menuItem.action {
		case #selector(changeValue(_:)): targetVariable != nil
		case #selector(evaluateAnyway(_:)): targetWatch.map(debugger.canEvaluateAnyway) == true
		default: targetWatch != nil
		}
	}

	@objc private func evaluateAnyway(_ sender: Any?) {
		if let targetWatch { debugger.evaluateAnyway(at: targetWatch) }
	}

	@objc private func valueDoubleClicked(_ sender: Any?) {
		if let targetWatch, debugger.canEvaluateAnyway(at: targetWatch) { debugger.evaluateAnyway(at: targetWatch) } else { changeValue(sender) }
	}

	/// The variable whose value can be changed, under the mouse or selected.
	private var targetVariable: DelveSession.Variable? {
		guard case .paused = debugger.state else { return nil }
		let row = variables.clickedRow >= 0 ? variables.clickedRow : variables.selectedRow
		let variable = (variables.item(atRow: row) as? Item)?.variable
		return variable?.target == nil ? nil : variable
	}

	@objc private func changeValue(_ sender: Any?) {
		guard let variable = targetVariable, let target = variable.target else { return }
		askValue(of: target, text: target.literal)
	}

	func askValue(of target: DebugValueTarget, text: String, problem: String? = nil) {
		guard let window = view.window else { return }
		let alert = NSAlert()
		alert.messageText = Strings.debug.changeValueTitle(name: String(target.name.prefix(200)))
		let field = NSTextField(string: text)
		field.keepOnOneLine()
		field.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
		field.setAccessibilityLabel(Strings.debug.value)
		// The text and the field under it, as wide as each other.
		alert.setWideText(problem ?? Strings.debug.changeValueDetail)
		if let area = alert.accessoryView {
			area.setFrameSize(NSSize(width: max(area.frame.width, 440), height: area.frame.height))
			for view in area.subviews { view.setFrameOrigin(NSPoint(x: view.frame.minX, y: 34)) }
			area.setFrameSize(NSSize(width: area.frame.width, height: area.frame.height + 34))
			field.frame = NSRect(x: 4, y: 0, width: area.frame.width - 4, height: 24)
			area.addSubview(field)
		}
		alert.addButton(withTitle: Strings.debug.changeValueButton)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = field
		alert.beginSheetModal(for: window) { [weak self] response in
			MainActor.assumeIsolated {
				guard response == .alertFirstButtonReturn, let self else { return }
				let value = field.stringValue.trimmingCharacters(in: .whitespaces)
				guard !value.isEmpty else { return }
				Task {
					// Asked again with the reason, after this sheet is gone.
					if let problem = await self.debugger.setValue(value, of: target) { self.askValue(of: target, text: value, problem: problem) }
				}
			}
		}
	}

	@objc private func frameClicked(_ sender: Any?) {
		if frames.clickedRow >= 0 { debugger.select(frame: frames.clickedRow) }
	}

	// MARK: Frames

	func numberOfRows(in tableView: NSTableView) -> Int { debugger.frames.count }

	func tableViewSelectionDidChange(_ notification: Notification) {
		guard notification.object as? NSTableView === frames, NSApp.currentEvent?.type == .keyDown,
		      frames.selectedRow >= 0, frames.selectedRow != debugger.selectedFrame else { return }
		debugger.select(frame: frames.selectedRow)
		// Showing the line took the focus to the editor.
		DispatchQueue.main.async { [weak self] in self?.focus() }
	}

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		guard debugger.frames.indices.contains(row) else { return nil }
		let frame = debugger.frames[row]
		let place = frame.file.map { "  \($0.lastPathComponent):\(frame.line)" } ?? ""
		return cell(frame.function + place, in: tableView)
	}

	// MARK: Variables

	func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
		(item as? Item).map { $0.children?.count ?? 0 } ?? items.count
	}

	func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
		(item as? Item)?.children?[index] ?? items[index]
	}

	func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
		((item as? Item)?.variable.reference ?? 0) > 0
	}

	func outlineViewItemWillExpand(_ notification: Notification) {
		guard let item = notification.userInfo?["NSObject"] as? Item, item.children == nil, !item.isLoading else { return }
		item.isLoading = true
		Task {
			let children = await debugger.children(of: item.variable)
			item.children = children.map { Item($0, parent: item) }
			item.isLoading = false
			variables.reloadItem(item, reloadChildren: true)
			restoreExpanded(item.children ?? [])
		}
	}

	func outlineViewItemDidExpand(_ notification: Notification) {
		if let item = notification.userInfo?["NSObject"] as? Item { expanded.insert(item.path) }
	}

	func outlineViewItemDidCollapse(_ notification: Notification) {
		if let item = notification.userInfo?["NSObject"] as? Item { expanded.remove(item.path) }
	}

	func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
		guard let item = item as? Item else { return nil }
		let isName = tableColumn?.identifier.rawValue == "name"
		let view = cell(isName ? item.variable.name : item.variable.value, in: outlineView)
		// Watches are set apart from the variables.
		(view as? NSTextField)?.font = isName && item.watch != nil ? MinorMetrics.list.boldFont : MinorMetrics.list.font
		return view
	}

	private func cell(_ text: String, in table: NSTableView) -> NSView {
		let id = NSUserInterfaceItemIdentifier("text")
		let field = table.makeView(withIdentifier: id, owner: nil) as? NSTextField ?? {
			let field = NSTextField(labelWithString: "")
			field.identifier = id
			field.lineBreakMode = .byTruncatingTail
			field.font = MinorMetrics.list.font
			return field
		}()
		// A value may hold line breaks.
		field.stringValue = String(text.prefix(1000)).replacingOccurrences(of: "\n", with: " ")
		field.toolTip = String(text.prefix(1000))
		return field
	}
}
