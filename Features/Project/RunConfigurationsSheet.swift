import AppKit
import MinorUI

/// Run › Configurations › Edit: the list of the project's run configurations and the details of
/// the selected one. Everything is saved at once, or nothing with Cancel.
@MainActor
final class RunConfigurationsSheet: NSObject, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
	/// A configuration being edited.
	struct Draft {
		var configuration: RunConfiguration
		var variables: [EnvironmentRows.Item]
		/// As saved, nil for a new one.
		let original: RunConfiguration?

		init(_ saved: RunConfiguration, isNew: Bool = false) {
			configuration = saved
			original = isNew ? nil : saved
			variables = saved.variables.map {
				EnvironmentRows.Item(name: $0.name, value: $0.value, isSecret: $0.isSecret, storedName: $0.isSecret ? $0.name : nil,
				                     isDecided: true)
			}
		}

		/// As it will be saved, without secret values.
		var result: RunConfiguration {
			var result = configuration
			result.variables = kept.map { .init(name: $0.name, value: $0.isSecret ? "" : $0.value, isSecret: $0.isSecret) }
			return result
		}

		private var kept: [EnvironmentRows.Item] {
			variables.filter { !$0.isBlank }.map { item in
				var item = item
				item.protect()
				return item
			}
		}

		private var secrets: [EnvironmentRows.Item] { kept.filter(\.isSecret) }
		private func isUntouched(_ item: EnvironmentRows.Item) -> Bool { item.value.isEmpty && item.storedName != nil }

		var isChanged: Bool { result != original || secrets.contains { !isUntouched($0) } }

		/// New secret values by name.
		var typed: [String: String] {
			Dictionary(secrets.filter { !isUntouched($0) }.map { ($0.name, $0.value) }) { $1 }
		}

		/// The names under which untouched secret values are saved, by their name now.
		var stored: [String: String] {
			Dictionary(secrets.filter(isUntouched).map { ($0.name, $0.storedName ?? $0.name) }) { $1 }
		}
	}

	private let project: Project
	private let file: URL?
	private let onRun: @MainActor (RunConfiguration, _ debug: Bool) -> Void
	let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 820, height: 440), styleMask: [.titled, .resizable],
	                    backing: .buffered, defer: true)
	private(set) var drafts: [Draft] = []
	private var removed: [RunConfiguration] = []
	private var selected: Int?

	private let table = NSTableView()
	private let removeButton = NSButton()
	private let grid = NSGridView()
	private let emptyLabel = NSTextField(wrappingLabelWithString: Strings.runConfiguration.empty)
	private let name = NSTextField()
	private let kind = NSPopUpButton()
	private let target = NSTextField()
	private let chooseButton = NSButton(title: Strings.common.choose, target: nil, action: nil)
	private let script = NSPopUpButton()
	private let arguments = NSTextField()
	private let environment = EnvironmentRows()
	private let note = SavedSheet.note("")
	private let saveButton = NSButton(title: Strings.common.save, target: nil, action: nil)
	private let runButton = NSButton(title: Strings.run.menu, target: nil, action: nil)
	private let debugButton = NSButton(title: Strings.runConfiguration.debug, target: nil, action: nil)
	private var isSaving = false

	/// `file` is the one in the editor, a new configuration runs it.
	init(project: Project, file: URL?, onRun: @escaping @MainActor (RunConfiguration, _ debug: Bool) -> Void) {
		self.project = project
		self.file = file
		self.onRun = onRun
		super.init()
		drafts = RunConfigurations.load(project).map { Draft($0) }
		build()
		if drafts.isEmpty { add() } else { select(0) }
	}

	func present(on window: NSWindow) {
		// The completion handler keeps the sheet alive while it is shown.
		window.beginSheet(panel) { _ in _ = self }
	}

	// MARK: Building

	private func build() {
		panel.title = Strings.runConfiguration.menu
		panel.contentMinSize = NSSize(width: 700, height: 400)
		let list = buildList(), buttons = buildButtons()
		buildGrid()
		emptyLabel.textColor = .secondaryLabelColor
		emptyLabel.alignment = .center
		let content = NSView()
		for v in [list, grid, emptyLabel, buttons] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			content.addSubview(v)
		}
		NSLayoutConstraint.activate([
			list.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
			list.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
			list.widthAnchor.constraint(equalToConstant: 190),
			list.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -20),
			grid.topAnchor.constraint(equalTo: list.topAnchor),
			grid.leadingAnchor.constraint(equalTo: list.trailingAnchor, constant: 20),
			grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
			grid.bottomAnchor.constraint(equalTo: list.bottomAnchor),
			emptyLabel.centerXAnchor.constraint(equalTo: grid.centerXAnchor),
			emptyLabel.centerYAnchor.constraint(equalTo: list.centerYAnchor),
			emptyLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
			buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
			buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
		])
		panel.contentView = content
		panel.initialFirstResponder = name
	}

	private func buildList() -> NSView {
		table.addTableColumn(NSTableColumn(identifier: .init("name")))
		table.headerView = nil
		MinorMetrics.list.apply(to: table)
		table.dataSource = self
		table.delegate = self
		table.setAccessibilityLabel(Strings.runConfiguration.menu)
		let scroll = NSScrollView()
		scroll.documentView = table
		scroll.hasVerticalScroller = true
		scroll.borderType = .lineBorder
		let addButton = NSButton()
		for (button, symbol, title, action) in [
			(addButton, "plus", Strings.common.add, #selector(addPressed(_:))),
			(removeButton, "minus", Strings.savedList.delete, #selector(removePressed(_:))),
		] {
			button.image = NSImage.symbol(symbol, title)
			button.toolTip = title
			button.bezelStyle = .smallSquare
			button.target = self
			button.action = action
			button.widthAnchor.constraint(equalToConstant: 26).isActive = true
			button.heightAnchor.constraint(equalToConstant: 22).isActive = true
		}
		let bar = NSStackView(views: [addButton, removeButton])
		bar.spacing = 4
		let stack = NSStackView(views: [scroll, bar])
		stack.orientation = .vertical
		stack.alignment = .leading
		stack.spacing = 6
		scroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
		return stack
	}

	private func buildGrid() {
		kind.addItems(withTitles: RunConfiguration.Kind.allCases.map(Self.title))
		for control in [kind, script] {
			control.target = self
			control.action = #selector(popupChanged(_:))
		}
		for field in [name, target, arguments] {
			field.delegate = self
			field.keepOnOneLine()
		}
		name.placeholderString = Strings.common.required
		arguments.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
		chooseButton.target = self
		chooseButton.action = #selector(choosePressed(_:))
		environment.onChange = { [weak self] in
			guard let self, let selected else { return }
			drafts[selected].variables = environment.items
			update()
		}
		environment.view.setContentHuggingPriority(.init(1), for: .vertical)
		environment.view.heightAnchor.constraint(greaterThanOrEqualToConstant: 90).isActive = true
		let targets = SavedSheet.row([target, script, chooseButton])
		script.setContentHuggingPriority(.init(1), for: .horizontal)
		for (label, view) in [
			(Strings.common.name, name), (Strings.runConfiguration.kind, kind), (Strings.runConfiguration.target, targets),
			(Strings.debug.arguments, arguments), (Strings.runConfiguration.environment, environment.view),
		] as [(String, NSView)] {
			let field = NSTextField(labelWithString: label.label)
			field.alignment = .right
			// The fields take the free width.
			field.setContentHuggingPriority(.required, for: .horizontal)
			view.setContentHuggingPriority(.init(1), for: .horizontal)
			grid.addRow(with: [field, view])
		}
		grid.addRow(with: [NSGridCell.emptyContentView, note])
		grid.rowSpacing = 8
		grid.columnSpacing = 8
		grid.column(at: 0).xPlacement = .trailing
		grid.column(at: 1).xPlacement = .fill
		grid.rowAlignment = .firstBaseline
		grid.row(at: 4).rowAlignment = .none
		grid.row(at: 4).yPlacement = .fill
		grid.cell(atColumnIndex: 0, rowIndex: 4).yPlacement = .top
		note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
	}

	private func buildButtons() -> NSView {
		let cancel = NSButton(title: Strings.common.cancel, target: self, action: #selector(cancelPressed(_:)))
		cancel.keyEquivalent = "\u{1b}"
		saveButton.keyEquivalent = "\r"
		for (button, action) in [(saveButton, #selector(savePressed(_:))), (runButton, #selector(runPressed(_:))),
		                         (debugButton, #selector(debugPressed(_:)))] {
			button.target = self
			button.action = action
		}
		let stack = NSStackView(views: [debugButton, runButton, cancel, saveButton])
		stack.spacing = 12
		return stack
	}

	private static func title(_ kind: RunConfiguration.Kind) -> String {
		switch kind {
		case .file: Strings.runConfiguration.file
		case .tests: Strings.panel.tests
		case .composerScript: Strings.runConfiguration.composerScript
		}
	}

	// MARK: Showing

	func select(_ index: Int?) {
		selected = index
		table.reloadData()
		if let index { table.selectRowIndexes([index], byExtendingSelection: false) }
		grid.isHidden = index == nil
		emptyLabel.isHidden = index != nil
		if let index {
			let shown = drafts[index].configuration
			name.stringValue = shown.name
			kind.selectItem(at: RunConfiguration.Kind.allCases.firstIndex(of: shown.kind) ?? 0)
			arguments.stringValue = shown.arguments
			environment.show(drafts[index].variables)
			showTarget()
		}
		update()
	}

	private func showTarget() {
		guard let selected else { return }
		let shown = drafts[selected].configuration
		let isScript = shown.kind == .composerScript
		script.isHidden = !isScript
		target.isHidden = isScript
		chooseButton.isHidden = isScript
		target.stringValue = isScript ? "" : shown.target
		target.placeholderString = shown.kind == .tests ? Strings.runConfiguration.allTests : Strings.common.required
		guard isScript else { return }
		script.removeAllItems()
		var names = ProjectRun.composerScripts(project.url)
		// One that is gone from composer.json stays chosen.
		if !shown.target.isEmpty, !names.contains(shown.target) { names.append(shown.target) }
		for name in names { script.menu?.addItem(NSMenuItem(title: name, action: nil, keyEquivalent: "")) }
		if shown.target.isEmpty { drafts[selected].configuration.target = names.first ?? "" }
		script.selectItem(withTitle: drafts[selected].configuration.target)
	}

	/// Buttons and the explanation under the fields.
	private func update() {
		let current = selected.map { drafts[$0].result }
		let problem = current?.problem
		note.stringValue = problem.map(RunConfigurations.explanation) ?? Strings.runConfiguration.hint
		note.textColor = problem == nil ? .secondaryLabelColor : .systemRed
		removeButton.isEnabled = selected != nil && !isSaving
		saveButton.isEnabled = !isSaving && problem == nil
		runButton.isEnabled = saveButton.isEnabled && selected != nil
		debugButton.isEnabled = runButton.isEnabled && current.map(RunConfigurations.canDebug) == true
	}

	func numberOfRows(in tableView: NSTableView) -> Int { drafts.count }

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		let configuration = drafts[row].configuration
		let field = NSTextField(labelWithString: configuration.name.isEmpty ? Strings.runConfiguration.untitled : configuration.name)
		field.font = MinorMetrics.list.font
		field.lineBreakMode = .byTruncatingTail
		field.translatesAutoresizingMaskIntoConstraints = false
		let cell = NSTableCellView()
		cell.addSubview(field)
		cell.textField = field
		NSLayoutConstraint.activate([
			field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
			field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
			field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
		])
		return cell
	}

	func tableViewSelectionDidChange(_ notification: Notification) {
		let row = table.selectedRow
		guard row != selected else { return }
		// A click under the rows keeps the shown one.
		guard drafts.indices.contains(row) else {
			if let selected { table.selectRowIndexes([selected], byExtendingSelection: false) }
			return
		}
		select(row)
	}

	// MARK: Editing

	func controlTextDidChange(_ notification: Notification) {
		guard let selected else { return }
		drafts[selected].configuration.name = SavedSheet.trimmed(name)
		drafts[selected].configuration.arguments = SavedSheet.trimmed(arguments)
		if drafts[selected].configuration.kind != .composerScript {
			drafts[selected].configuration.target = SavedSheet.trimmed(target)
		}
		if notification.object as? NSTextField === name {
			table.reloadData(forRowIndexes: [selected], columnIndexes: [0])
		}
		update()
	}

	@objc private func popupChanged(_ sender: NSPopUpButton) {
		guard let selected else { return }
		if sender === kind {
			let chosen = RunConfiguration.Kind.allCases[max(kind.indexOfSelectedItem, 0)]
			guard chosen != drafts[selected].configuration.kind else { return }
			drafts[selected].configuration.kind = chosen
			drafts[selected].configuration.target = ""
			showTarget()
		} else {
			drafts[selected].configuration.target = script.titleOfSelectedItem ?? ""
		}
		update()
	}

	@objc private func choosePressed(_ sender: Any?) {
		let open = NSOpenPanel()
		open.directoryURL = project.url
		open.beginSheetModal(for: panel) { [weak self] response in
			guard response == .OK, let url = open.url, let self else { return }
			MainActor.assumeIsolated { self.use(url) }
		}
	}

	private func use(_ url: URL) {
		guard let selected else { return }
		guard let path = relativePath(url) else {
			note.stringValue = Strings.runConfiguration.missingFile(path: url.lastPathComponent)
			note.textColor = .systemRed
			return
		}
		drafts[selected].configuration.target = path
		target.stringValue = path
		update()
	}

	/// The path inside the project, nil for a file elsewhere.
	private func relativePath(_ url: URL) -> String? {
		for (file, root) in [(url.standardizedFileURL.path, project.url.standardizedFileURL.path),
		                     (url.resolvingSymlinksInPath().path, project.url.resolvingSymlinksInPath().path)]
			where file.hasPrefix(root + "/") {
			return String(file.dropFirst(root.count + 1))
		}
		return nil
	}

	private func add() {
		var new = RunConfiguration()
		if let file, ProjectRun.canRun(file), let path = relativePath(file) {
			new.target = path
			new.name = file.lastPathComponent
		}
		drafts.append(Draft(new, isNew: true))
		select(drafts.count - 1)
		panel.makeFirstResponder(name)
	}

	@objc private func addPressed(_ sender: Any?) {
		panel.makeFirstResponder(nil)
		add()
	}

	@objc private func removePressed(_ sender: Any?) {
		guard let index = selected else { return }
		panel.makeFirstResponder(nil)
		if let original = drafts.remove(at: index).original { removed.append(original) }
		select(drafts.isEmpty ? nil : min(index, drafts.count - 1))
	}

	// MARK: Saving

	@objc private func savePressed(_ sender: Any?) { save {} }
	@objc private func runPressed(_ sender: Any?) { saveAndRun(debug: false) }
	@objc private func debugPressed(_ sender: Any?) { saveAndRun(debug: true) }
	@objc private func cancelPressed(_ sender: Any?) { close() }

	private func saveAndRun(debug: Bool) {
		guard let selected else { return }
		let id = drafts[selected].configuration.id
		save { [self] in
			if let saved = drafts.first(where: { $0.configuration.id == id })?.result { onRun(saved, debug) }
		}
	}

	/// Saves what changed and closes. An error keeps the sheet open and an incomplete configuration
	/// is shown instead.
	private func save(_ done: @escaping @MainActor () -> Void) {
		panel.makeFirstResponder(nil)
		update()
		guard saveButton.isEnabled else { return }
		if let incomplete = drafts.firstIndex(where: { $0.result.problem != nil }) { return select(incomplete) }
		isSaving = true
		update()
		Task {
			do {
				for (index, draft) in drafts.enumerated() where draft.isChanged {
					try await RunConfigurations.save(draft.result, typed: draft.typed, kept: draft.stored, project: project)
					// Not again when a later one fails.
					drafts[index] = Draft(draft.result)
				}
				while let last = removed.last {
					try await RunConfigurations.remove(last, project: project)
					removed.removeLast()
				}
				// Cancel pressed meanwhile starts nothing.
				guard panel.sheetParent != nil else { return }
				close()
				done()
			} catch {
				isSaving = false
				update()
				NSAlert(error: error).beginSheetModal(for: panel, completionHandler: nil)
			}
		}
	}

	private func close() { panel.sheetParent?.endSheet(panel) }
}
