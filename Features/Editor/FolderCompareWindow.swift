import AppKit
import MinorUI

/// File › Compare Folders…: the files that differ between two folders. A double click on a
/// changed file opens it side by side.
@MainActor
final class FolderCompareWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
	let window: NSWindow
	var onClose: (() -> Void)?
	private let old: URL, new: URL
	private var items: [FolderDiff.Item] = []
	private let table = NSTableView()
	private let note = NSTextField(labelWithString: "")
	private var compareWindows: [CompareWindow] = []

	init(old: URL, new: URL) {
		self.old = old
		self.new = new
		window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 560),
		                  styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
		super.init()
		window.title = Strings.compare.compareFolders
		window.subtitle = "\(old.lastPathComponent) ↔ \(new.lastPathComponent)"
		window.isReleasedWhenClosed = false
		for (id, title, width) in [("status", Strings.compare.status, 150.0), ("path", Strings.compare.file, 600.0)] {
			let column = NSTableColumn(identifier: .init(id))
			column.title = title
			column.width = width
			table.addTableColumn(column)
		}
		MinorMetrics.list.apply(to: table)
		table.dataSource = self
		table.delegate = self
		table.target = self
		table.doubleAction = #selector(open(_:))
		table.setAccessibilityLabel(Strings.compare.compareFolders)
		let scroll = NSScrollView()
		scroll.documentView = table
		scroll.hasVerticalScroller = true
		let paths = NSTextField(labelWithString: "\(old.path(percentEncoded: false))\n\(new.path(percentEncoded: false))")
		for label in [paths, note] {
			label.textColor = .secondaryLabelColor
			label.font = .systemFont(ofSize: 11)
			label.lineBreakMode = .byTruncatingMiddle
		}
		let stack = NSStackView(views: [paths, scroll, note])
		stack.orientation = .vertical
		stack.alignment = .leading
		stack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
		scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
		scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
		window.contentView = stack
		window.delegate = self
		window.center()
		window.makeKeyAndOrderFront(nil)
		note.stringValue = Strings.compare.comparing
		Task {
			let (old, new) = (old, new)
			let diff = await Task.detached(priority: .userInitiated) { FolderDiff.compare(old: old, new: new) }.value
			items = diff.items
			table.reloadData()
			note.stringValue = diff.truncated ? Strings.compare.foldersTruncated(limit: FolderDiff.maxItems)
				: (items.isEmpty ? Strings.compare.foldersIdentical : "")
		}
	}

	func numberOfRows(in tableView: NSTableView) -> Int { items.count }

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		let item = items[row]
		let text: String
		if tableColumn?.identifier.rawValue == "status" {
			switch item.status {
			case .different: text = Strings.compare.changed
			case .onlyOld: text = Strings.compare.onlyInFirst
			case .onlyNew: text = Strings.compare.onlyInSecond
			}
		} else {
			text = item.path
		}
		let field = NSTextField(labelWithString: text)
		field.font = MinorMetrics.list.font
		field.lineBreakMode = .byTruncatingMiddle
		return field
	}

	@objc private func open(_ sender: Any?) {
		guard items.indices.contains(table.clickedRow), items[table.clickedRow].status == .different else { return }
		let path = items[table.clickedRow].path
		let a = old.appendingPathComponent(path), b = new.appendingPathComponent(path)
		guard let left = CompareSources.text(BoundedRead.data(a, limit: 8 << 20), charset: .windows1250),
		      let right = CompareSources.text(BoundedRead.data(b, limit: 8 << 20), charset: .windows1250) else { return NSSound.beep() }
		let compare = CompareWindow(title: path, old: left, new: right, oldLabel: a.path(percentEncoded: false), newLabel: b.path(percentEncoded: false))
		compare.onClose = { [weak self, weak compare] in self?.compareWindows.removeAll { $0 === compare } }
		compareWindows.append(compare)
	}

	func windowWillClose(_ notification: Notification) { onClose?() }
}
