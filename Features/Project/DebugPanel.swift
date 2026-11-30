import AppKit

/// Debug: a section of the bottom panel with the controls of the session, the frames of the
/// stopped program, their variables and what the program writes.
@MainActor
final class DebugPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate {
	let view = NSView()
	private let debugger: Debugger
	private let status = NSTextField(labelWithString: "")
	private let frames = ActionTable()
	private let variables = ResultsOutline()
	private let console: NSTextView
	private let consoleScroll: NSScrollView
	private var resume = NSButton(), steps: [NSButton] = [], stopButton = NSButton()
	private var items: [Item] = []
	private var shown: [DelveSession.Variable] = []
	/// The console keeps the end of a long output.
	private static let consoleLimit = 200_000

	private final class Item {
		let variable: DelveSession.Variable
		var children: [Item]?
		var isLoading = false
		init(_ variable: DelveSession.Variable) { self.variable = variable }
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
		let bar = NSStackView(views: [resume] + steps + [stopButton, status])
		bar.spacing = 4
		bar.setCustomSpacing(10, after: stopButton)

		frames.addTableColumn(NSTableColumn(identifier: .init("frame")))
		frames.headerView = nil
		frames.dataSource = self
		frames.delegate = self
		frames.target = self
		frames.action = #selector(frameClicked(_:))
		frames.setAccessibilityLabel(Strings.debug.frames)
		for (id, title) in [("name", Strings.debug.name), ("value", Strings.debug.value)] {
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
			table.rowSizeStyle = .small
			table.rowHeight = 20
		}
		console.isEditable = false
		console.isRichText = false
		console.drawsBackground = false
		consoleScroll.drawsBackground = false
		console.setAccessibilityLabel(Strings.debug.output)

		let split = NSSplitView()
		split.isVertical = true
		split.dividerStyle = .thin
		for table in [frames, variables] as [NSTableView] {
			let scroll = NSScrollView()
			scroll.documentView = table
			scroll.hasVerticalScroller = true
			scroll.autohidesScrollers = true
			scroll.drawsBackground = false
			split.addArrangedSubview(scroll)
		}
		split.addArrangedSubview(consoleScroll)
		split.autosaveName = "DebugPanelSplit"
		for v in split.arrangedSubviews { v.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true }
		// How the width is first shared; a dragged divider is stronger.
		for (v, share) in zip(split.arrangedSubviews, [0.28, 0.4]) {
			let width = v.widthAnchor.constraint(equalTo: split.widthAnchor, multiplier: share)
			width.priority = NSLayoutConstraint.Priority(270)
			width.isActive = true
		}
		for (i, weight) in [Float(260), 250, 249].enumerated() {
			split.setHoldingPriority(NSLayoutConstraint.Priority(weight), forSubviewAt: i)
		}
		for v in [bar, split] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			view.addSubview(v)
		}
		NSLayoutConstraint.activate([
			bar.topAnchor.constraint(equalTo: view.topAnchor, constant: 6),
			bar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
			bar.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -8),
			split.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 6),
			split.leadingAnchor.constraint(equalTo: view.leadingAnchor),
			split.trailingAnchor.constraint(equalTo: view.trailingAnchor),
			split.bottomAnchor.constraint(equalTo: view.bottomAnchor),
		])
	}

	/// Puts the keyboard focus on the frames.
	func focus() { view.window?.makeFirstResponder(frames) }

	private func reload() {
		let isPaused = if case .paused = debugger.state { true } else { false }
		let title = isPaused ? Strings.debug.resume : Strings.debug.pause
		resume.image = NSImage.symbol(isPaused ? "play.fill" : "pause.fill", title)
		resume.toolTip = title
		resume.isEnabled = isPaused || debugger.state == .running
		for button in steps { button.isEnabled = isPaused }
		stopButton.isEnabled = debugger.state != .idle
		let old = status.stringValue
		status.stringValue = debugger.status.isEmpty ? Strings.debug.panelEmpty : debugger.status
		if status.stringValue != old { NSAccessibility.post(element: status, notification: .valueChanged) }
		frames.reloadData()
		if debugger.frames.indices.contains(debugger.selectedFrame) {
			frames.selectRowIndexes([debugger.selectedFrame], byExtendingSelection: false)
		}
		if shown != debugger.variables {
			shown = debugger.variables
			items = shown.map(Item.init)
			variables.reloadData()
		}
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
			item.children = children.map(Item.init)
			item.isLoading = false
			variables.reloadItem(item, reloadChildren: true)
		}
	}

	func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
		guard let variable = (item as? Item)?.variable else { return nil }
		return cell(tableColumn?.identifier.rawValue == "name" ? variable.name : variable.value, in: outlineView)
	}

	private func cell(_ text: String, in table: NSTableView) -> NSView {
		let id = NSUserInterfaceItemIdentifier("text")
		let field = table.makeView(withIdentifier: id, owner: nil) as? NSTextField ?? {
			let field = NSTextField(labelWithString: "")
			field.identifier = id
			field.lineBreakMode = .byTruncatingTail
			field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
			return field
		}()
		// A value may hold line breaks.
		field.stringValue = String(text.prefix(1000)).replacingOccurrences(of: "\n", with: " ")
		field.toolTip = String(text.prefix(1000))
		return field
	}
}
