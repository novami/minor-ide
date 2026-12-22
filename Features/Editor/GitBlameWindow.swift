import AppKit

/// Git › Blame…: every line of the file as on disk with the commit and author that last
/// changed it. A line that is not committed yet says so.
@MainActor
final class GitBlameWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
	let window: NSWindow
	var onClose: (() -> Void)?
	private var lines: [GitBlameLine] = []
	private let table = NSTableView()
	private let emptyLabel = NSTextField(wrappingLabelWithString: Strings.git.noHistory)

	private static let dateFormat: DateFormatter = {
		let f = DateFormatter()
		f.dateStyle = .medium
		f.timeStyle = .none
		return f
	}()

	init(file: URL) {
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
		let scroll = FilledScrollView()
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
		window.title = file.lastPathComponent
		window.subtitle = Strings.git.blame
		window.isReleasedWhenClosed = false
		window.delegate = self
		window.center()
		window.makeKeyAndOrderFront(nil)
		Task {
			guard let git = await ToolsModel.shared.gitTool() else { return }
			let result = await Task.detached(priority: .userInitiated) { () -> [GitBlameLine]? in
				guard let root = git.repositoryRoot(of: file.deletingLastPathComponent()),
				      let path = GitHistoryWindow.repositoryPath(of: file, root: root) else { return nil }
				return try? git.blame(path: path, in: root).get()
			}.value
			lines = result ?? []
			table.reloadData()
			emptyLabel.isHidden = !lines.isEmpty
			scroll.isHidden = lines.isEmpty
		}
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
