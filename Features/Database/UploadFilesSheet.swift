import AppKit
import MinorUI

/// Uploads several files of a repository to a server: the changed ones, or those of a commit.
/// Every file is first compared with the server. What the server has from Git, or does not have at
/// all, can go there at once. A file with a change of its own opens a comparison before it is replaced.
@MainActor
final class UploadFilesSheet: NSObject, NSTableViewDataSource, NSTableViewDelegate {
	struct File {
		/// Relative to the root of the repository.
		let path: String
		var isUntracked = false
	}

	private enum State: Equatable {
		case waiting, outside, unsupported, unreadable, deletedHere, same, new, uploaded
		/// The server has this version from Git.
		case committed(Data)
		case differs
		case failed(String)

		var canUpload: Bool {
			switch self {
			case .new, .committed, .differs, .failed: true
			default: false
			}
		}
	}

	private struct Item {
		let file: File
		let url: URL
		var remote: String?
		var state = State.waiting
		var isChecked = false
	}

	/// Sheets are shown one at a time and keep themselves until they end.
	private static var shown: [UploadFilesSheet] = []

	let window: NSWindow
	private let project: Project
	private let root: URL
	private var items: [Item]
	private let servers: [RemoteServer]
	private var server: RemoteServer?
	private var checks = 0
	private var isChecking = false
	private var isUploading = false
	private var stops = false
	private let picker = NSPopUpButton()
	private let status = NSTextField(wrappingLabelWithString: "")
	private let spinner = NSProgressIndicator()
	private let bar = NSProgressIndicator()
	private let table = NSTableView()
	private lazy var refresh = button(Strings.common.checkAgain, #selector(checkAgain))
	private lazy var compare = button(Strings.compare.compare, #selector(compareSelected))
	private lazy var close = button(Strings.menu.close, #selector(closeClicked))
	private lazy var upload = button(Strings.server.upload, #selector(uploadClicked))

	/// Shows the sheet over `parent`, or says that there is no server or no file.
	static func present(_ files: [File], in root: URL, project: Project, over parent: NSWindow) {
		guard project.isTrusted, parent.attachedSheet == nil else { return }
		let servers = SavedList.scopes(project).flatMap { Servers.store($0).load() }
		guard !servers.isEmpty, !files.isEmpty else {
			let alert = NSAlert()
			alert.messageText = files.isEmpty ? Strings.server.noChanges : Strings.server.addServerFirst
			return alert.beginSheetModal(for: parent)
		}
		let sheet = UploadFilesSheet(files, root: root, project: project, servers: servers)
		shown.append(sheet)
		parent.beginSheet(sheet.window) { _ in shown.removeAll { $0 === sheet } }
		sheet.window.makeFirstResponder(sheet.table)
		sheet.check()
	}

	private init(_ files: [File], root: URL, project: Project, servers: [RemoteServer]) {
		self.project = project
		// Existing folders have one form of the path, so a deleted file in them is mapped like the others.
		let root = root.resolvingSymlinksInPath()
		self.root = root
		self.servers = servers
		items = files.map { Item(file: $0, url: root.appendingPathComponent($0.path)) }
		server = servers.first { project.serverBrowser.openLink(of: $0.id) != nil } ?? (servers.count == 1 ? servers[0] : nil)
		window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 460), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
		super.init()
		window.isReleasedWhenClosed = false
		window.minSize = NSSize(width: 560, height: 300)
		build()
		update()
	}

	private func button(_ title: String, _ action: Selector) -> NSButton { NSButton(title: title, target: self, action: action) }

	private func build() {
		let title = NSTextField(labelWithString: Strings.server.uploadFiles)
		title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
		picker.addItem(withTitle: Strings.savedList.chooseServer)
		for server in servers { // not by title, two servers may have the same name
			picker.menu?.addItem(withTitle: server.name + (server.production ? " — " + Strings.savedList.production : ""), action: nil, keyEquivalent: "")
		}
		picker.selectItem(at: server.flatMap { chosen in servers.firstIndex { $0.id == chosen.id } }.map { $0 + 1 } ?? 0)
		picker.target = self
		picker.action = #selector(serverPicked)
		picker.setAccessibilityLabel(Strings.panel.server)
		bar.style = .bar
		bar.isIndeterminate = false
		bar.isHidden = true
		spinner.style = .spinning
		spinner.controlSize = .small
		spinner.isDisplayedWhenStopped = false
		let top = NSStackView(views: [picker, refresh, spinner])

		for (id, title, width) in [("file", Strings.compare.file, 430.0), ("state", Strings.compare.status, 270.0)] {
			let column = NSTableColumn(identifier: .init(id))
			column.title = title
			column.width = width
			column.minWidth = 120
			table.addTableColumn(column)
		}
		MinorMetrics.list.apply(to: table)
		table.dataSource = self
		table.delegate = self
		table.target = self
		table.doubleAction = #selector(compareSelected)
		table.setAccessibilityLabel(Strings.server.uploadFiles)
		let scroll = NSScrollView()
		scroll.documentView = table
		scroll.hasVerticalScroller = true
		scroll.autohidesScrollers = true
		scroll.borderType = .bezelBorder
		scroll.setContentHuggingPriority(.init(1), for: .vertical)

		status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		compare.toolTip = Strings.server.compareHint
		close.keyEquivalent = "\u{1b}"
		let spacer = NSView()
		spacer.setContentHuggingPriority(.init(1), for: .horizontal)
		let bottom = NSStackView(views: [compare, spacer, close, upload])
		let stack = NSStackView(views: [title, top, scroll, bar, status, bottom])
		stack.orientation = .vertical
		stack.alignment = .leading
		stack.spacing = 10
		stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
		for row in [scroll, bar, status, bottom] { row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true }
		window.contentView = stack
	}

	// MARK: Checking

	@objc private func serverPicked() {
		let index = picker.indexOfSelectedItem - 1
		server = servers.indices.contains(index) ? servers[index] : nil
		check()
	}

	@objc private func checkAgain() { check() }

	/// Finds out what the server has of every file.
	private func check() {
		checks += 1
		let current = checks
		for index in items.indices { (items[index].state, items[index].isChecked, items[index].remote) = (.waiting, false, nil) }
		isChecking = server != nil
		say("")
		update()
		guard let server else { return }
		Task {
			do {
				try await check(server, current)
			} catch {
				if current == checks, !(error is CancellationError) { say(error.localizedDescription, isError: true) }
			}
			guard current == checks else { return }
			isChecking = false
			update()
		}
	}

	private func check(_ server: RemoteServer, _ current: Int) async throws {
		for item in items { // the files are read from disk
			if let doc = FileDocument.document(for: item.url), doc.isEdited { _ = doc.autoSave() }
		}
		let link = try await project.remoteFiles.link(for: server)
		let folder = try await ServerConnector.resolvedFolder(link, folder: server.remotePath)
		guard current == checks else { return }
		let remotes = items.map { server.remotePath(of: $0.url, in: project.url, root: folder) }
		guard let sums = await link.sums(remotes.compactMap(\.self)) else { throw DatabaseError(Strings.server.cannotCheck) }
		let git = await ToolsModel.shared.gitTool()
		let files = items.map(\.file), root = root
		let states = await Task.detached(priority: .userInitiated) {
			var next = sums.makeIterator()
			return zip(files, remotes).map { file, remote -> State in
				guard remote != nil, let sum = next.next() else { return .outside }
				return Self.state(of: file, on: sum, git: git, root: root)
			}
		}.value
		guard current == checks else { return }
		for index in items.indices {
			let state = states[index]
			items[index].remote = remotes[index]
			items[index].state = state
			// What is not in Git may be a private note, and a changed file on the server wants a look first.
			items[index].isChecked = state.canUpload && state != .differs && !items[index].file.isUntracked
		}
		if states.contains(.differs) { say(Strings.server.differsInfo) }
	}

	nonisolated private static func state(of file: File, on server: RemoteLink.Sum, git: GitTool?, root: URL) -> State {
		let url = root.appendingPathComponent(file.path)
		guard let kind = try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType else {
			return server == .missing ? .same : .deletedHere
		}
		// A link could send a file from anywhere, a folder is a repository of its own.
		guard kind == .typeRegular, let mine = BoundedRead.data(url, limit: 256 << 20) else { return .unsupported }
		switch server {
		case .missing: return .new
		case .unreadable: return .unreadable
		case .file(let sum):
			if sum == PosixChecksum.sum(mine) { return .same }
			return git?.committedContents(path: file.path, sum: sum, in: root).map(State.committed) ?? .differs
		}
	}

	// MARK: Uploading

	@objc private func uploadClicked() {
		guard let server, !isChecking, !isUploading else { return }
		let chosen = items.indices.filter { items[$0].isChecked && items[$0].state.canUpload }
		guard !chosen.isEmpty else { return }
		Task {
			if server.production {
				guard await RemoteFiles.ask(Strings.server.rsyncProductionQuestion(name: server.name), detail: Strings.server.productionWrites,
				                            button: Strings.server.upload, over: window) else { return }
			}
			await send(chosen, to: server, reviewFirst: false)
		}
	}

	/// Shows the selected file next to the server's version, from where it can be uploaded.
	@objc private func compareSelected() {
		let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
		guard let server, canCompare(row) else { return }
		Task { await send([row], to: server, reviewFirst: true) }
	}

	private func canCompare(_ row: Int) -> Bool {
		guard items.indices.contains(row), !isChecking, !isUploading else { return false }
		return switch items[row].state {
		case .committed, .differs, .failed: true
		default: false
		}
	}

	/// One file after another. An error ends it, the rest stays checked.
	private func send(_ rows: [Int], to server: RemoteServer, reviewFirst: Bool) async {
		guard !isUploading else { return }
		isUploading = true
		stops = false
		say("")
		update()
		bar.isHidden = rows.count < 2
		defer { bar.isHidden = true }
		for (done, row) in rows.enumerated() where !stops {
			guard let remote = items[row].remote else { continue }
			let share = Double(done) / Double(rows.count)
			bar.doubleValue = share * 100
			if rows.count > 1 { say(share.formatted(.percent.precision(.fractionLength(0))) + " · " + items[row].file.path) }
			table.scrollRowToVisible(row)
			var base: Data?, review = reviewFirst
			switch items[row].state {
			case .committed(let data): base = data
			case .new: break
			default: review = true
			}
			do {
				if try await project.remoteFiles.send(items[row].url, to: remote, on: server, base: base, reviewFirst: review, over: window) {
					(items[row].state, items[row].isChecked) = (.uploaded, false)
				}
			} catch {
				stops = true
				if !(error is CancellationError) {
					items[row].state = .failed(error.localizedDescription)
					say(Strings.server.uploadStopped(name: items[row].url.lastPathComponent) + " " + error.localizedDescription, isError: true)
				}
			}
			update()
		}
		isUploading = false
		if !stops { say("") }
		update()
	}

	/// Ends the sheet, or an upload after the file being sent.
	@objc private func closeClicked() {
		if isUploading {
			stops = true
			return update()
		}
		checks += 1
		window.sheetParent?.endSheet(window)
		window.orderOut(nil)
	}

	// MARK: Showing

	private func say(_ text: String, isError: Bool = false) {
		status.stringValue = text
		status.textColor = isError ? .systemRed : .secondaryLabelColor
	}

	private func update() {
		let isBusy = isChecking || isUploading
		if isBusy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
		picker.isEnabled = !isUploading
		refresh.isEnabled = !isBusy && server != nil
		let count = items.count { $0.isChecked && $0.state.canUpload }
		upload.title = Strings.server.upload + (count > 0 ? " (\(count))" : "")
		upload.isEnabled = !isBusy && count > 0
		// A production server is never written to by a mere Return.
		upload.keyEquivalent = server?.production == true ? "" : "\r"
		close.title = isUploading ? Strings.database.stop : Strings.menu.close
		close.isEnabled = !(isUploading && stops)
		let selected = table.selectedRowIndexes
		table.reloadData()
		table.selectRowIndexes(selected, byExtendingSelection: false)
		compare.isEnabled = canCompare(table.selectedRow)
	}

	func tableViewSelectionDidChange(_ notification: Notification) { compare.isEnabled = canCompare(table.selectedRow) }

	func numberOfRows(in tableView: NSTableView) -> Int { items.count }

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		let item = items[row]
		if tableColumn?.identifier.rawValue == "file" {
			let box = NSButton(checkboxWithTitle: item.file.path, target: self, action: #selector(toggled(_:)))
			box.tag = row
			box.state = item.isChecked ? .on : .off
			box.isEnabled = item.state.canUpload && !isChecking && !isUploading
			box.lineBreakMode = .byTruncatingMiddle
			box.toolTip = item.remote ?? item.file.path
			return box
		}
		let (text, color) = Self.words(item, isChecking: isChecking)
		let label = NSTextField(labelWithString: text)
		label.textColor = color
		label.lineBreakMode = .byTruncatingTail
		label.toolTip = text
		label.translatesAutoresizingMaskIntoConstraints = false
		let cell = NSTableCellView()
		cell.textField = label
		cell.addSubview(label)
		NSLayoutConstraint.activate([
			label.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
			label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor),
			label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
		])
		return cell
	}

	private static func words(_ item: Item, isChecking: Bool) -> (String, NSColor) {
		switch item.state {
		case .waiting: (isChecking ? Strings.compare.comparing : "", .secondaryLabelColor)
		case .outside: (Strings.server.stateOutside, .secondaryLabelColor)
		case .unsupported: (Strings.server.stateUnsupported, .secondaryLabelColor)
		case .unreadable: (Strings.server.stateUnreadable, .systemRed)
		case .deletedHere: (Strings.server.stateDeleted, .secondaryLabelColor)
		case .same: (Strings.server.stateSame, .secondaryLabelColor)
		case .new: (item.file.isUntracked ? Strings.server.stateUntracked : Strings.server.stateNew, .labelColor)
		case .committed: (Strings.server.stateCommitted, .labelColor)
		case .differs: (Strings.server.stateDiffers, .systemOrange)
		case .uploaded: (Strings.server.stateUploaded, .systemGreen)
		case .failed(let words): (words.replacingOccurrences(of: "\n", with: " "), .systemRed)
		}
	}

	@objc private func toggled(_ box: NSButton) {
		guard items.indices.contains(box.tag) else { return }
		items[box.tag].isChecked = box.state == .on
		update()
	}
}
