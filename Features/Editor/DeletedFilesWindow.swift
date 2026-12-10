import AppKit
import MinorUI

/// File › Restore Deleted Files…: files of the project that are gone from disk but still
/// have a local history, restored from their newest version.
@MainActor
final class DeletedFilesWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
	let window: NSWindow
	var onClose: (() -> Void)?
	/// Called with a file that was restored.
	var onRestored: ((URL) -> Void)?
	private let folder: URL
	private var files: [(path: String, newest: LocalHistory.Version)] = []
	private let table = NSTableView()
	private let restoreButton = NSButton()
	private let emptyLabel = NSTextField(wrappingLabelWithString: Strings.localHistory.noDeletedFiles)

	private static let dateFormat: DateFormatter = {
		let f = DateFormatter()
		f.dateStyle = .medium
		f.timeStyle = .short
		return f
	}()

	init(folder: URL) {
		self.folder = folder.standardizedFileURL
		window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 460),
		                  styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
		super.init()
		window.title = Strings.localHistory.restoreDeletedFiles
		window.subtitle = folder.lastPathComponent
		window.isReleasedWhenClosed = false
		for (id, title, width) in [("path", Strings.compare.file, 480.0), ("date", Strings.localHistory.lastSaved, 180.0)] {
			let column = NSTableColumn(identifier: .init(id))
			column.title = title
			column.width = width
			table.addTableColumn(column)
		}
		MinorMetrics.list.apply(to: table)
		table.dataSource = self
		table.delegate = self
		table.allowsMultipleSelection = true
		table.setAccessibilityLabel(Strings.localHistory.restoreDeletedFiles)
		let scroll = NSScrollView()
		scroll.documentView = table
		scroll.hasVerticalScroller = true
		restoreButton.title = Strings.localHistory.restore
		restoreButton.bezelStyle = .push
		restoreButton.target = self
		restoreButton.action = #selector(restore(_:))
		emptyLabel.textColor = .secondaryLabelColor
		emptyLabel.alignment = .center
		let content = NSView()
		for view in [scroll, restoreButton, emptyLabel] as [NSView] {
			view.translatesAutoresizingMaskIntoConstraints = false
			content.addSubview(view)
		}
		NSLayoutConstraint.activate([
			scroll.topAnchor.constraint(equalTo: content.topAnchor),
			scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
			scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
			restoreButton.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 12),
			restoreButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
			restoreButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
			emptyLabel.centerXAnchor.constraint(equalTo: content.centerXAnchor),
			emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
			emptyLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 420)
		])
		window.contentView = content
		window.delegate = self
		window.center()
		reload()
		window.makeKeyAndOrderFront(nil)
	}

	private func reload() {
		let folder = folder, history = FileDocument.history
		Task {
			let found = await Task.detached(priority: .userInitiated) { history?.deletedFiles(under: folder) ?? [] }.value
			files = found
			table.reloadData()
			emptyLabel.isHidden = !files.isEmpty
			restoreButton.isEnabled = !files.isEmpty
		}
	}

	func numberOfRows(in tableView: NSTableView) -> Int { files.count }

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		let file = files[row]
		let text: String
		if tableColumn?.identifier.rawValue == "path" {
			text = String(file.path.dropFirst(folder.path.count + 1))
		} else {
			text = Self.dateFormat.string(from: file.newest.date)
		}
		let field = NSTextField(labelWithString: text)
		field.font = MinorMetrics.list.font
		field.lineBreakMode = .byTruncatingMiddle
		return field
	}

	/// Writes the newest version back, never over a file that is there again.
	@objc private func restore(_ sender: Any?) {
		let chosen = table.selectedRowIndexes.map { files[$0] }
		var failed = 0
		for file in chosen {
			let url = URL(fileURLWithPath: file.path)
			guard url.path.hasPrefix(folder.path + "/"), let data = try? Data(contentsOf: file.newest.url) else { failed += 1; continue }
			do {
				try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
				try data.write(to: url, options: .withoutOverwriting)
				onRestored?(url)
			} catch {
				failed += 1
			}
		}
		if failed > 0 { NSSound.beep() }
		reload()
	}

	func windowWillClose(_ notification: Notification) { onClose?() }
}
