import AppKit
import MinorUI

/// Database › SQL History: the statements run in the project, to search, copy or open in a
/// new query.
@MainActor
final class SQLHistoryWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
	let window: NSWindow
	var onClose: (() -> Void)?
	/// Called with the text of the chosen statement.
	var onOpen: ((String) -> Void)?
	private let history: SQLHistory
	private var all: [SQLHistory.Entry] = []
	private var shown: [SQLHistory.Entry] = []
	private let search = NSSearchField()
	private let table = NSTableView()
	private let detail: NSTextView
	private let buttons = [NSButton(), NSButton(), NSButton()]
	private let emptyLabel = NSTextField(wrappingLabelWithString: Strings.history.none)
	private let note = NSTextField(wrappingLabelWithString: Strings.history.privacy)

	private static let dateFormat: DateFormatter = {
		let f = DateFormatter()
		f.dateStyle = .short
		f.timeStyle = .short
		return f
	}()

	init(history: SQLHistory) {
		self.history = history
		window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 600),
		                  styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
		let scroll = NSTextView.scrollableTextView()
		detail = scroll.documentView as? NSTextView ?? NSTextView()
		super.init()
		window.title = Strings.history.menu
		window.isReleasedWhenClosed = false
		window.delegate = self
		detail.isEditable = false
		detail.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
		detail.textContainerInset = NSSize(width: 6, height: 8)
		search.placeholderString = Strings.history.search
		search.setAccessibilityLabel(Strings.history.search)
		search.delegate = self
		for (id, title, width) in [("sql", Strings.history.statement, 480.0), ("connection", Strings.history.connection, 150.0),
		                           ("time", Strings.history.time, 140.0)] {
			let column = NSTableColumn(identifier: .init(id))
			column.title = title
			column.width = width
			table.addTableColumn(column)
		}
		MinorMetrics.list.apply(to: table)
		table.dataSource = self
		table.delegate = self
		table.doubleAction = #selector(open(_:))
		table.target = self
		table.setAccessibilityLabel(Strings.history.menu)
		let list = NSScrollView()
		list.documentView = table
		list.hasVerticalScroller = true
		list.autohidesScrollers = true
		let split = NSSplitView()
		split.isVertical = false
		split.dividerStyle = .thin
		split.addArrangedSubview(list)
		split.addArrangedSubview(scroll)
		list.heightAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
		scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
		for (button, (title, action)) in zip(buttons, [(Strings.history.open, #selector(open(_:))), (Strings.common.copy, #selector(copy(_:))),
		                                               (Strings.history.clear, #selector(clear(_:)))]) {
			button.title = title
			button.bezelStyle = .push
			button.target = self
			button.action = action
		}
		let bar = NSStackView(views: buttons)
		let content = NSView()
		note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		note.textColor = .secondaryLabelColor
		for view in [search, split, bar, note, emptyLabel] as [NSView] {
			view.translatesAutoresizingMaskIntoConstraints = false
			content.addSubview(view)
		}
		NSLayoutConstraint.activate([
			search.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
			search.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
			search.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
			split.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 10),
			split.leadingAnchor.constraint(equalTo: content.leadingAnchor),
			split.trailingAnchor.constraint(equalTo: content.trailingAnchor),
			note.topAnchor.constraint(equalTo: split.bottomAnchor, constant: 10),
			note.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
			note.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
			bar.topAnchor.constraint(equalTo: note.bottomAnchor, constant: 10),
			bar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
			bar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
			emptyLabel.centerXAnchor.constraint(equalTo: list.centerXAnchor),
			emptyLabel.centerYAnchor.constraint(equalTo: list.centerYAnchor),
			emptyLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 420)
		])
		emptyLabel.textColor = .secondaryLabelColor
		window.contentView = content
		window.center()
		reload()
		window.makeKeyAndOrderFront(nil)
		window.makeFirstResponder(search)
	}

	func windowWillClose(_ notification: Notification) { onClose?() }

	func windowDidBecomeKey(_ notification: Notification) { reload() }

	func controlTextDidChange(_ obj: Notification) { filter() }

	func reload() {
		all = history.load()
		filter()
	}

	private func filter() {
		let query = search.stringValue.trimmingCharacters(in: .whitespaces)
		shown = query.isEmpty ? all : all.filter { $0.sql.localizedCaseInsensitiveContains(query) }
		table.reloadData()
		emptyLabel.isHidden = !all.isEmpty
		if !shown.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
		showSelected()
	}

	private var selected: SQLHistory.Entry? { shown.indices.contains(table.selectedRow) ? shown[table.selectedRow] : nil }

	private func showSelected() {
		buttons[0].isEnabled = selected != nil
		buttons[1].isEnabled = selected != nil
		buttons[2].isEnabled = !all.isEmpty
		detail.string = selected?.sql ?? ""
	}

	func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		guard shown.indices.contains(row), let id = tableColumn?.identifier.rawValue else { return nil }
		let entry = shown[row]
		let text: String
		switch id {
		case "sql": text = entry.sql.split(whereSeparator: \.isWhitespace).joined(separator: " ")
		case "connection": text = entry.connection
		default: text = Self.dateFormat.string(from: entry.date)
		}
		let field = NSTextField(labelWithString: text)
		field.font = MinorMetrics.list.font
		field.lineBreakMode = .byTruncatingTail
		return field
	}

	func tableViewSelectionDidChange(_ notification: Notification) { showSelected() }

	@objc private func open(_ sender: Any?) {
		guard let sql = selected?.sql else { return }
		onOpen?(sql)
	}

	@objc private func copy(_ sender: Any?) {
		guard let sql = selected?.sql else { return }
		NSPasteboard.general.clearContents()
		NSPasteboard.general.setString(sql, forType: .string)
	}

	@objc private func clear(_ sender: Any?) {
		let alert = NSAlert()
		alert.messageText = Strings.history.clearQuestion
		alert.informativeText = Strings.history.clearDetail
		alert.alertStyle = .warning
		alert.addButton(withTitle: Strings.history.clear)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { [weak self] response in
			guard response == .alertFirstButtonReturn else { return }
			self?.history.clear()
			self?.reload()
		}
	}
}
