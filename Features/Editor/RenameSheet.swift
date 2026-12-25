import AppKit
import MinorUI

/// The Rename sheet: the new name, below it every changed line as it will read, refreshed
/// while typing. Rename applies the change.
@MainActor
final class RenameSheet: NSObject, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
	private struct Row {
		let url: URL
		let line: FileSearchLine
		/// A place that may belong to the change.
		var possible: WorkspaceEdit.Possible?
		/// Its line while it is not chosen.
		var kept: FileSearchLine?
	}

	private enum Item {
		case title(String)
		case row(Row)
	}

	private let panel: NSPanel
	private let field = NSTextField()
	/// Stands in for the field.
	private let choice: NSPopUpButton?
	private let table = ToggleTable()
	/// The lines around the selected change.
	private let context = NSTextField(labelWithString: "")
	/// Whether to list the places that were not chosen once the rest is changed.
	private let showsLeft = NSButton(checkboxWithTitle: Strings.codeActions.showLeftPlaces, target: nil, action: nil)
	private let status = NSTextField(labelWithString: "")
	private let renameButton = NSButton()
	private let remarks = NSTextField(wrappingLabelWithString: "")
	private let original: String
	private let allowsEmpty: Bool
	private let isProposal: Bool
	private let hint: String
	private let root: URL?
	private let compute: @MainActor (String) async throws -> WorkspaceEdit?
	var encoding: PositionEncoding = .utf16
	var onApply: ((WorkspaceEdit) -> Bool)?
	var onClose: (() -> Void)?
	private var rows: [Row] = []
	private var items: [Item] = []
	private var edit: WorkspaceEdit?
	/// Places the user ticked, kept while the name changes.
	private var chosen: Set<WorkspaceEdit.Possible.Key> = []
	private var task: Task<Void, Never>?

	/// Other words for another use of the sheet.
	struct Style {
		let title: String
		let label: String
		let hint: String
		let button: String
		/// What the field holds at first.
		let field: String
		/// Whether an empty field is a valid answer.
		var allowsEmpty = false
		/// Whether what the field holds at first already is an answer, as the proposed name of something new.
		var isProposal = false
		/// Choices instead of the field. The answer is the number of the chosen one.
		var choices: [String] = []
	}

	init(name: String, root: URL?, style: Style? = nil, compute: @escaping @MainActor (String) async throws -> WorkspaceEdit?) {
		original = style?.field ?? name
		allowsEmpty = style?.allowsEmpty ?? false
		isProposal = style?.isProposal ?? false
		hint = style?.hint ?? Strings.codeActions.typeNewName
		choice = style.flatMap { $0.choices.isEmpty ? nil : NSPopUpButton() }
		self.root = root
		self.compute = compute
		panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 380), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
		super.init()
		panel.minSize = NSSize(width: 440, height: 280)
		let title = NSTextField(labelWithString: style?.title ?? Strings.codeActions.renameSymbol(name: name))
		title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
		title.lineBreakMode = .byTruncatingMiddle
		field.keepOnOneLine(keepingLineBreaks: true) // a default value of a parameter can have several lines
		field.stringValue = style?.field ?? name
		field.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
		field.delegate = self
		field.setAccessibilityLabel(style?.label ?? Strings.codeActions.newName)
		choice?.addItems(withTitles: style?.choices ?? [])
		choice?.target = self
		choice?.action = #selector(choicePicked(_:))
		choice?.setAccessibilityLabel(style?.label)
		let grid = NSGridView(views: [[NSTextField(labelWithString: style?.label ?? Strings.common.newName.label), choice ?? field]])
		grid.rowAlignment = .firstBaseline

		let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Change"))
		table.addTableColumn(column)
		table.headerView = nil
		table.usesAutomaticRowHeights = false
		MinorMetrics.list.apply(to: table)
		table.style = .plain
		table.dataSource = self
		table.delegate = self
		table.setAccessibilityLabel(Strings.common.changes)
		table.onToggle = { [weak self] in self?.toggle(row: $0) }
		context.maximumNumberOfLines = 5
		context.isHidden = true
		context.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		showsLeft.isHidden = true
		showsLeft.state = .on
		let scroll = NSScrollView()
		scroll.documentView = table
		scroll.hasVerticalScroller = true
		scroll.borderType = .bezelBorder
		scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true

		status.textColor = .secondaryLabelColor
		status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		status.lineBreakMode = .byTruncatingTail
		let note = NSTextField(wrappingLabelWithString: Strings.refactor.changesInfo)
		note.textColor = .secondaryLabelColor
		note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		note.setContentCompressionResistancePriority(.required, for: .vertical)

		renameButton.title = style?.button ?? Strings.codeActions.rename
		renameButton.bezelStyle = .rounded
		renameButton.keyEquivalent = "\r"
		renameButton.target = self
		renameButton.action = #selector(apply(_:))
		renameButton.isEnabled = false
		let cancelButton = NSButton(title: Strings.common.cancel, target: self, action: #selector(cancel(_:)))
		cancelButton.keyEquivalent = "\u{1b}"
		let buttons = NSStackView(views: [status, NSView(), cancelButton, renameButton])
		status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

		remarks.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		remarks.setContentCompressionResistancePriority(.required, for: .vertical)
		remarks.isHidden = true

		let stack = NSStackView(views: [title, grid, scroll, context, showsLeft, remarks, note, buttons])
		stack.orientation = .vertical
		stack.alignment = .leading
		stack.spacing = 10
		stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
		for v in [title, grid, scroll, context, remarks, note, buttons] as [NSView] {
			v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
		}
		scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
		panel.contentView = stack
	}

	func begin(on window: NSWindow) {
		window.beginSheet(panel)
		panel.makeFirstResponder(choice ?? field)
		field.currentEditor()?.selectAll(nil)
		status.stringValue = hint
		if isProposal { refresh() }
	}

	// MARK: Preview

	func controlTextDidChange(_ obj: Notification) { refresh() }

	@objc private func choicePicked(_ sender: Any?) { refresh() }

#if DEBUG
	/// For the language server check: types `name`, then the state of the preview.
	func type(_ name: String) {
		field.stringValue = name
		refresh()
	}
	var isReady: Bool { renameButton.isEnabled }
	var statusText: String { status.stringValue }
	var remarksText: String { remarks.stringValue }
	var rowsForSnapshot: [String] { rows.filter { $0.possible == nil }.map { NavigationController.path($0.url, root: root) + ":" + String($0.line.line + 1) + " " + $0.line.text } }
	var possibleForSnapshot: [String] {
		rows.compactMap { row in row.possible.map { (chosen.contains($0.key) ? "[x] " : $0.isChangeable ? "[ ] " : "    ") + NavigationController.path(row.url, root: root) + ":" + String(row.line.line + 1) + " " + $0.note } }
	}
	/// Ticks the possible place at the position and shows what is around it.
	func choosePossible(_ at: Int) {
		let rows = items.indices.filter { if case .row(let row) = items[$0] { row.possible != nil } else { false } }
		guard rows.indices.contains(at) else { return }
		toggle(row: rows[at])
		table.selectRowIndexes([rows[at]], byExtendingSelection: false)
	}
	func confirm() { apply(nil) }
#endif

	private func refresh() {
		task?.cancel()
		edit = nil
		renameButton.isEnabled = false
		remarks.isHidden = true
		let name = choice.map { String($0.indexOfSelectedItem) } ?? field.stringValue.trimmingCharacters(in: .whitespaces)
		guard allowsEmpty || !name.isEmpty, isProposal || name != original else {
			show([], status: hint)
			return
		}
		status.stringValue = Strings.codeActions.lookingForChanges
		task = Task { [weak self] in
			try? await Task.sleep(for: .milliseconds(250)) // not a request per keystroke
			guard let self, !Task.isCancelled else { return }
			do {
				let edit = try await compute(name)
				guard !Task.isCancelled else { return }
				guard let edit, !edit.isEmpty || !edit.possible.isEmpty else { return show([], status: Strings.codeActions.nothingToChange) }
				let rows = await Self.rows(edit, encoding: encoding)
				guard !Task.isCancelled else { return }
				self.edit = edit
				show(rows, status: "")
				showCount()
				remarks.stringValue = edit.remarks.joined(separator: "\n")
				remarks.isHidden = edit.remarks.isEmpty
				if edit.hasFileOperations { status.stringValue = Strings.codeActions.fileOperationsUnsupported }
			} catch is CancellationError {
			} catch {
				guard !Task.isCancelled else { return }
				show([], status: CodeActionController.message(error))
				status.textColor = .systemRed
			}
		}
	}

	private func show(_ rows: [Row], status text: String) {
		self.rows = rows
		let possible = rows.filter { $0.possible != nil }, sure = rows.filter { $0.possible == nil }
		items = possible.isEmpty ? sure.map(Item.row)
			: (sure.isEmpty ? [] : [.title(Strings.codeActions.certainPlaces(count: edit?.editCount ?? sure.count))]) + sure.map(Item.row)
				+ [.title(Strings.codeActions.possiblePlaces(count: possible.count))] + possible.map(Item.row)
		showsLeft.isHidden = !possible.contains { $0.possible?.isChangeable == true }
		if !possible.isEmpty, let size = panel.contentView?.frame.size, size.height < Self.roomy.height || size.width < Self.roomy.width {
			panel.setContentSize(NSSize(width: max(size.width, Self.roomy.width), height: max(size.height, Self.roomy.height)))
		}
		context.isHidden = true
		table.reloadData()
		status.textColor = .secondaryLabelColor
		status.stringValue = text
	}

	/// The size once there are two groups of places.
	private static let roomy = NSSize(width: 720, height: 500)

	/// The edit with what the user ticked.
	private var chosenEdit: WorkspaceEdit? { edit.map { edit in edit.including(edit.possible.filter { chosen.contains($0.key) }) } }

	private func showCount() {
		guard let edit = chosenEdit else { return }
		status.stringValue = Strings.codeActions.changeCount(count: edit.editCount) + " " + Strings.common.inFiles(count: edit.files.count)
		renameButton.isEnabled = !edit.isEmpty && !edit.hasFileOperations
	}

	private func toggle(row: Int) {
		guard items.indices.contains(row), case .row(let item) = items[row], let possible = item.possible, possible.isChangeable else { return }
		if chosen.remove(possible.key) == nil { chosen.insert(possible.key) }
		table.reloadData(forRowIndexes: [row], columnIndexes: [0])
		showCount()
	}

	@objc private func ticked(_ sender: NSButton) { toggle(row: table.row(for: sender)) }

	/// The changed lines of every file (open files from their text, the rest from disk).
	private static func rows(_ edit: WorkspaceEdit, encoding: PositionEncoding) async -> [Row] {
		var open: [URL: Rope] = [:]
		for url in Set(edit.files.compactMap(\.url) + edit.possible.map(\.url)) { if let doc = FileDocument.document(for: url) { open[url] = doc.text.rope } }
		return await Task.detached(priority: .userInitiated) {
			var rows: [Row] = [], ropes = open
			func text(of url: URL) -> Rope? {
				if ropes[url] == nil { ropes[url] = BoundedRead.data(url, limit: PHPIndexer.maxFileSize).map { Rope(bytes: [UInt8]($0)) } }
				return ropes[url]
			}
			for f in edit.files {
				guard let url = f.url, let rope = text(of: url) else { continue }
				guard let list = rope.replacements(f.edits, encoding: encoding) else { continue }
				rows += rope.previewLines(list).map { Row(url: url, line: $0) }
			}
			rows.sort { ($0.url.path, $0.line.line) < ($1.url.path, $1.line.line) }
			for place in edit.possible {
				guard let rope = text(of: place.url), let list = rope.replacements([place.edit], encoding: encoding),
				      let line = rope.previewLines(list).first, let kept = rope.previewLines(list.map { ($0.0, place.expected) }).first else { continue }
				rows.append(Row(url: place.url, line: line, possible: place, kept: kept))
			}
			return rows
		}.value
	}

	func numberOfRows(in tableView: NSTableView) -> Int { items.count }

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		let id = NSUserInterfaceItemIdentifier("ChangeRow")
		let cell = tableView.makeView(withIdentifier: id, owner: self) as? ChangeCell ?? {
			let cell = ChangeCell()
			cell.identifier = id
			cell.tick.target = self
			cell.tick.action = #selector(ticked(_:))
			return cell
		}()
		guard case .row(let r) = items[row] else {
			if case .title(let title) = items[row] { cell.show(title: title) }
			return cell
		}
		let isChosen = r.possible.map { chosen.contains($0.key) } ?? true, line = isChosen ? r.line : r.kept ?? r.line
		cell.show(text(line, of: r.url), note: r.possible?.note, tick: r.possible.flatMap { $0.isChangeable ? isChosen : nil }, isIndented: r.possible != nil)
		return cell
	}

	private func text(_ line: FileSearchLine, of url: URL) -> NSAttributedString {
		let font = MinorMetrics.list.font, mono = MinorMetrics.list.codeFont
		let place = NavigationController.path(url, root: root) + ":" + String(line.line + 1) + "  "
		let text = NSMutableAttributedString(string: place, attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor])
		// Marks are byte ranges of the line.
		let bytes = Array(line.text.utf8)
		var at = 0
		var leading = true
		for mark in line.ranges where mark.lowerBound >= at && mark.upperBound <= bytes.count {
			var before = String(decoding: bytes[at..<mark.lowerBound], as: UTF8.self)
			if leading { before = String(before.drop { $0 == " " || $0 == "\t" }) }
			leading = false
			text.append(NSAttributedString(string: before, attributes: [.font: mono, .foregroundColor: NSColor.labelColor]))
			text.append(NSAttributedString(string: String(decoding: bytes[mark], as: UTF8.self), attributes: [
				.font: NSFont.monospacedSystemFont(ofSize: MinorMetrics.list.fontSize, weight: .bold),
				.foregroundColor: NSColor.labelColor,
				.backgroundColor: NSColor.findHighlightColor.withAlphaComponent(0.35),
			]))
			at = mark.upperBound
		}
		text.append(NSAttributedString(string: String(decoding: bytes[min(at, bytes.count)...], as: UTF8.self),
		                               attributes: [.font: mono, .foregroundColor: NSColor.labelColor]))
		// Text with attributes wraps by its own style, whatever the field says.
		let style = NSMutableParagraphStyle()
		style.lineBreakMode = .byTruncatingTail
		text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
		return text
	}

	func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
		if case .row = items[row] { true } else { false }
	}

	/// Shows the lines around the selected place as they are now.
	func tableViewSelectionDidChange(_ notification: Notification) {
		guard items.indices.contains(table.selectedRow), case .row(let row) = items[table.selectedRow],
		      let rope = FileDocument.document(for: row.url)?.text.rope ?? BoundedRead.data(row.url, limit: PHPIndexer.maxFileSize).map({ Rope(bytes: [UInt8]($0)) }) else {
			context.isHidden = true
			return
		}
		let lines = max(0, row.line.line - 2)...min(max(rope.lineCount - 1, 0), row.line.line + 2)
		let texts = lines.map { line in
			let range = rope.lineRange(line)
			return String(rope.string(in: range.lowerBound..<rope.scalarBoundary(atOrBefore: min(range.upperBound, range.lowerBound + 300))).trimmingCharacters(in: .newlines).replacing("\t", with: "    "))
		}
		let indent = texts.filter { !$0.allSatisfy(\.isWhitespace) }.map { $0.prefix { $0 == " " }.count }.min() ?? 0
		let style = NSMutableParagraphStyle()
		style.lineBreakMode = .byTruncatingTail
		let result = NSMutableAttributedString()
		for (line, text) in zip(lines, texts) {
			result.append(NSAttributedString(string: (result.length > 0 ? "\n" : "") + text.dropFirst(min(indent, text.prefix { $0 == " " }.count)), attributes: [
				.font: MinorMetrics.list.codeFont, .paragraphStyle: style,
				.foregroundColor: line == row.line.line ? NSColor.labelColor : NSColor.secondaryLabelColor,
			]))
		}
		context.attributedStringValue = result
		context.isHidden = false
		table.scrollRowToVisible(table.selectedRow)
	}

	// MARK: Buttons

	@objc private func apply(_ sender: Any?) {
		guard let edit, let whole = chosenEdit, !whole.isEmpty, onApply?(whole) ?? false else { return }
		let left = showsLeft.isHidden || showsLeft.state != .on ? [] : whole.left(edit.possible.filter { !chosen.contains($0.key) })
		let window = panel.sheetParent?.delegate as? DocumentWindow, encoding = encoding
		close()
		if !left.isEmpty { window?.showUsages(original) { await NavigationTarget.resolve(left, encoding: encoding) } }
	}

	@objc private func cancel(_ sender: Any?) { close() }

	private func close() {
		task?.cancel()
		panel.sheetParent?.endSheet(panel)
		onClose?()
	}
}

/// A change: its place and line, for one that is not certain with a tick and the reason. Or the title of a group.
private final class ChangeCell: NSTableCellView {
	let tick = NSButton(checkboxWithTitle: "", target: nil, action: nil)
	private let text = NSTextField(labelWithString: "")
	private let note = NSTextField(labelWithString: "")
	private var leading: NSLayoutConstraint?

	init() {
		super.init(frame: .zero)
		text.lineBreakMode = .byTruncatingTail
		text.maximumNumberOfLines = 1
		text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		note.textColor = .secondaryLabelColor
		note.setContentHuggingPriority(.required, for: .horizontal)
		tick.controlSize = .small
		for view in [tick, text, note] as [NSView] {
			view.translatesAutoresizingMaskIntoConstraints = false
			addSubview(view)
			view.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
		}
		textField = text
		let leading = text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4)
		self.leading = leading
		NSLayoutConstraint.activate([
			leading,
			tick.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
			note.leadingAnchor.constraint(greaterThanOrEqualTo: text.trailingAnchor, constant: 8),
			note.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
		])
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

	func show(title: String) {
		text.attributedStringValue = NSAttributedString(string: title, attributes: [
			.font: NSFont.systemFont(ofSize: MinorMetrics.list.fontSize, weight: .semibold), .foregroundColor: NSColor.labelColor,
		])
		note.stringValue = ""
		tick.isHidden = true
		leading?.constant = 4
	}

	/// `tick` is nil for a place that cannot change.
	func show(_ line: NSAttributedString, note reason: String?, tick isChosen: Bool?, isIndented: Bool) {
		text.attributedStringValue = line
		text.toolTip = line.string
		note.stringValue = reason ?? ""
		tick.isHidden = isChosen == nil
		tick.state = isChosen == true ? .on : .off
		tick.setAccessibilityLabel(line.string)
		leading?.constant = isIndented ? 24 : 4
	}
}

/// The space bar ticks the selected row.
private final class ToggleTable: NSTableView {
	var onToggle: ((Int) -> Void)?

	override func keyDown(with event: NSEvent) {
		if event.charactersIgnoringModifiers == " ", selectedRow >= 0 { onToggle?(selectedRow) } else { super.keyDown(with: event) }
	}
}
