import AppKit

/// Git › Blame…: every line of the file as on disk with the commit and author that last
/// changed it. A line that is not committed yet says so. The context menu of a line goes to the
/// file as it was before that commit, the History window opens the file as of a commit.
@MainActor
final class GitBlameWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
	let window: NSWindow
	var onClose: (() -> Void)?
	private(set) var lines: [GitBlameLine] = []
	private let file: URL
	/// What is shown, nil for the file on disk, and what was shown before it with its top row.
	private var version: GitFileVersion?
	private var earlier: [(version: GitFileVersion?, row: Int)] = []
	private var token = 0
	private let table = NSTableView()
	private let scroll = FilledScrollView()
	private let emptyLabel = NSTextField(wrappingLabelWithString: Strings.git.noHistory)

	private static let dateFormat: DateFormatter = {
		let f = DateFormatter()
		f.dateStyle = .medium
		f.timeStyle = .none
		return f
	}()

	init(file: URL, version: GitFileVersion? = nil) {
		self.file = file
		self.version = version
		window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 650),
		                  styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
		super.init()
		for (id, title, width) in [("number", Strings.git.blameLine, 44), ("commit", Strings.git.commit, 140),
		                           ("author", Strings.git.blameAuthor, 150), ("date", Strings.git.blameDate, 110),
		                           ("text", Strings.git.blameText, 600)] as [(String, String, CGFloat)] {
			let column = NSTableColumn(identifier: .init(id))
			column.title = title
			column.width = width
			column.minWidth = 40
			table.addTableColumn(column)
		}
		table.dataSource = self
		table.delegate = self
		table.rowHeight = 17
		table.usesAlternatingRowBackgroundColors = true
		table.setAccessibilityLabel(Strings.git.blame)
		let menu = NSMenu()
		menu.delegate = self
		table.menu = menu
		scroll.documentView = table
		scroll.hasVerticalScroller = true
		scroll.hasHorizontalScroller = true
		emptyLabel.textColor = .secondaryLabelColor
		emptyLabel.alignment = .center
		emptyLabel.isHidden = true

		let content = NSView()
		for view in [scroll, emptyLabel] as [NSView] {
			view.translatesAutoresizingMaskIntoConstraints = false
			content.addSubview(view)
		}
		NSLayoutConstraint.activate([
			scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
			scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
			scroll.topAnchor.constraint(equalTo: content.topAnchor),
			scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor),
			emptyLabel.centerXAnchor.constraint(equalTo: content.centerXAnchor),
			emptyLabel.centerYAnchor.constraint(equalTo: content.centerYAnchor),
			emptyLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
		])
		window.contentView = content
		window.isReleasedWhenClosed = false
		window.delegate = self
		window.center()
		window.makeKeyAndOrderFront(nil)
		load(row: 0)
	}

	/// Reads the version to show and scrolls to `row`.
	private func load(row: Int) {
		token += 1
		let current = token, file = file, version = version
		window.title = version.map { ($0.path as NSString).lastPathComponent } ?? file.lastPathComponent
		window.subtitle = [Strings.git.blame, version.map { String($0.hash.prefix(8)) }].compactMap(\.self).joined(separator: " · ")
		Task {
			guard let git = await ToolsModel.shared.gitTool() else { return }
			let result = await Task.detached(priority: .userInitiated) { () -> [GitBlameLine]? in
				guard let root = git.repositoryRoot(of: file.deletingLastPathComponent()),
				      let path = version?.path ?? GitHistoryWindow.repositoryPath(of: file, root: root) else { return nil }
				return try? git.blame(path: path, revision: version?.hash, in: root).get()
			}.value
			guard current == token else { return }
			lines = result ?? []
			table.reloadData()
			emptyLabel.isHidden = !lines.isEmpty
			scroll.isHidden = lines.isEmpty
			guard !lines.isEmpty else { return }
			// The row goes to the top.
			table.scrollRowToVisible(lines.count - 1)
			table.scrollRowToVisible(min(row, lines.count - 1))
		}
	}

	private var topRow: Int { max(0, table.rows(in: table.visibleRect).location) }

	// MARK: Versions

	func menuNeedsUpdate(_ menu: NSMenu) { fill(menu, row: table.clickedRow) }

	func fill(_ menu: NSMenu, row: Int) {
		menu.removeAllItems()
		menu.autoenablesItems = false
		let previous = lines.indices.contains(row) ? lines[row].previous : nil
		let before = menu.addItem(withTitle: Strings.git.blameBefore, action: #selector(showBefore(_:)), keyEquivalent: "")
		before.representedObject = previous
		before.isEnabled = previous != nil
		let back = menu.addItem(withTitle: Strings.menu.back, action: #selector(goBack(_:)), keyEquivalent: "")
		back.isEnabled = !earlier.isEmpty
		for item in [before, back] { item.target = self }
	}

	@objc private func showBefore(_ sender: NSMenuItem) {
		guard let previous = sender.representedObject as? GitFileVersion else { return }
		let row = topRow
		earlier.append((version, row))
		version = previous
		load(row: row)
	}

	@objc private func goBack(_ sender: Any?) {
		guard let last = earlier.popLast() else { return }
		version = last.version
		load(row: last.row)
	}

	func windowWillClose(_ notification: Notification) { onClose?() }

	func numberOfRows(in tableView: NSTableView) -> Int { lines.count }

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		let line = lines[row]
		let text: String
		switch tableColumn?.identifier.rawValue {
		case "number": text = String(row + 1)
		case "commit": text = line.isCommitted ? line.shortHash : Strings.git.notCommitted
		case "author": text = line.isCommitted ? line.author : ""
		case "date": text = line.isCommitted ? Self.dateFormat.string(from: line.date) : ""
		default: text = line.text
		}
		let field = NSTextField(labelWithString: text)
		field.lineBreakMode = .byTruncatingTail
		field.font = tableColumn?.identifier.rawValue == "text"
			? .monospacedSystemFont(ofSize: 12, weight: .regular) : .systemFont(ofSize: NSFont.smallSystemFontSize)
		field.textColor = tableColumn?.identifier.rawValue == "text" ? .labelColor : .secondaryLabelColor
		field.toolTip = line.isCommitted ? line.summary : nil
		let cell = NSTableCellView()
		field.translatesAutoresizingMaskIntoConstraints = false
		cell.addSubview(field)
		NSLayoutConstraint.activate([
			field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
			field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
			field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
		])
		cell.textField = field
		return cell
	}
}
