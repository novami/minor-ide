import AppKit
import MinorUI

/// The Server section of the right panel: the saved servers, and under them the files of the
/// one that is open, as a tree read through its shared SSH connection. A file can be compared
/// with its local counterpart (the server's local folder maps to its remote folder), downloaded
/// or uploaded, and a folder synchronized with rsync in a terminal tab.
@MainActor
final class ServerBrowser: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
	private final class Node {
		let name: String
		let path: String
		let isFolder: Bool
		/// nil until the folder was read.
		var children: [Node]?
		var loading = false

		init(name: String, path: String, isFolder: Bool) {
			self.name = name
			self.path = path
			self.isFolder = isFolder
		}
	}

	private static let rowHeight: CGFloat = 28
	private static let iconSize: CGFloat = 20
	private static let excludesKey = "RsyncExcludes"
	private static let defaultExcludes = ".git, .DS_Store, .idea, node_modules"

	let view = NSSplitView()
	private let project: Project
	private let tree = NSView()
	private let title = NSTextField(labelWithString: "")
	private let message = NSTextField(wrappingLabelWithString: "")
	private let outline = ResultsOutline()
	private let scroll = NSScrollView()
	/// The server that is open as saved, where it is saved, and the server whose login it uses.
	private var server: RemoteServer?
	private var login: RemoteServer?
	private var link: RemoteLink?
	/// The folder the tree starts in, as the server resolved it.
	private var root = ""
	private var top: [Node] = []
	/// Raised by every connect, so a slow earlier one is dropped.
	private var connects = 0
	/// The sign-in in progress, so everyone needing the connection meanwhile waits for the same one.
	private var signingIn: Task<RemoteLink?, Never>?
	private var compareWindows: [CompareWindow] = []

	init(project: Project) {
		self.project = project
		super.init()
		build()
	}

	deinit { link?.close() }

	private func build() {
		title.font = .systemFont(ofSize: 13, weight: .semibold)
		title.lineBreakMode = .byTruncatingTail
		title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		message.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		message.textColor = .secondaryLabelColor
		message.isSelectable = true
		func button(_ symbol: String, _ label: String, _ action: Selector) -> NSButton {
			let b = NSButton(image: NSImage.symbol(symbol, label), target: self, action: action)
			b.bezelStyle = .toolbar
			b.showsBorderOnlyWhileMouseInside = true
			b.symbolConfiguration = .init(pointSize: 15, weight: .regular)
			b.toolTip = label
			b.widthAnchor.constraint(equalToConstant: 30).isActive = true
			b.heightAnchor.constraint(equalToConstant: 28).isActive = true
			return b
		}
		let bar = NSStackView(views: [
			title,
			button("terminal", Strings.server.openTerminal, #selector(openTerminal(_:))),
			button("arrow.clockwise", Strings.common.refresh, #selector(refresh(_:))),
			button("xmark", Strings.database.disconnect, #selector(disconnect(_:))),
		])
		bar.spacing = 6

		let column = NSTableColumn(identifier: .init("files"))
		outline.addTableColumn(column)
		outline.outlineTableColumn = column
		outline.headerView = nil
		outline.style = .plain
		MinorMetrics.list.apply(to: outline)
		outline.rowHeight = Self.rowHeight
		outline.columnAutoresizingStyle = .noColumnAutoresizing
		outline.dataSource = self
		outline.delegate = self
		outline.target = self
		outline.doubleAction = #selector(compare(_:))
		outline.setAccessibilityLabel(Strings.panel.server)
		let menu = NSMenu()
		menu.delegate = self
		outline.menu = menu
		scroll.documentView = outline
		scroll.hasVerticalScroller = true
		scroll.hasHorizontalScroller = true
		scroll.autohidesScrollers = true
		scroll.drawsBackground = false
		for v in [bar, message, scroll] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			tree.addSubview(v)
		}
		NSLayoutConstraint.activate([
			bar.topAnchor.constraint(equalTo: tree.topAnchor, constant: 6),
			bar.leadingAnchor.constraint(equalTo: tree.leadingAnchor, constant: 10),
			bar.trailingAnchor.constraint(equalTo: tree.trailingAnchor, constant: -10),
			message.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 4),
			message.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
			message.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
			scroll.topAnchor.constraint(equalTo: message.bottomAnchor, constant: 4),
			scroll.leadingAnchor.constraint(equalTo: tree.leadingAnchor),
			scroll.trailingAnchor.constraint(equalTo: tree.trailingAnchor),
			scroll.bottomAnchor.constraint(equalTo: tree.bottomAnchor),
		])

		var list = SavedList.servers
		list.openTitle = Strings.server.showFiles
		list.open = { [weak self] row in self?.open(row) ?? false }
		list.extraTitle = Strings.server.openTerminal
		list.extra = { [weak self] row in
			guard let server = Servers.store(row.scope).load().first(where: { $0.id == row.id }) else { return }
			self?.openTerminal(for: server)
		}
		view.isVertical = false
		view.dividerStyle = .thin
		let servers = SavedListView(list, project: project)
		for v in [servers, tree] {
			v.translatesAutoresizingMaskIntoConstraints = false
			view.addArrangedSubview(v)
		}
		view.setHoldingPriority(.defaultLow + 1, forSubviewAt: 0)
		servers.heightAnchor.constraint(greaterThanOrEqualToConstant: 60).isActive = true
		tree.heightAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
		tree.isHidden = true
	}

	// MARK: Connection

	/// Signs in and lists the server's folder, false when the server cannot be opened (FTPS, or no longer saved).
	func open(_ row: SavedRow) -> Bool {
		guard let saved = Servers.store(row.scope).load().first(where: { $0.id == row.id }), saved.kind != .ftps else { return false }
		server = saved
		login = ServerConnector.login(of: saved, project: project)
		link?.close()
		link = nil
		top = []
		outline.reloadData()
		if tree.isHidden {
			tree.isHidden = false
			view.layoutSubtreeIfNeeded()
			view.setPosition(min(160, view.bounds.height / 3), ofDividerAt: 0)
		}
		title.stringValue = saved.name
		title.textColor = saved.production ? .systemRed : .labelColor
		connect()
		return true
	}

	private func connect() {
		guard let server else { return }
		connects += 1
		let token = connects
		show(Strings.common.connecting)
		Task {
			do {
				let link = try await ServerConnector.open(server, password: nil, project: project)
				guard token == connects else { return link.close() }
				self.link = link
				root = try await ServerConnector.resolvedFolder(link, folder: server.remotePath)
				guard let entries = await link.list(root) else { throw DatabaseError(Strings.server.unreadableFolder(folder: root)) }
				guard token == connects else { return }
				top = nodes(entries, in: root)
				outline.reloadData()
				show(root)
				updateWidth()
			} catch is CancellationError {
				if token == connects { show("") }
			} catch {
				if token == connects { show(error.localizedDescription, isError: true) }
			}
		}
	}

	/// The connection, signed in again when it ended.
	private func ensureLink() async -> RemoteLink? {
		if let link, link.isRunning { return link }
		if let signingIn { return await signingIn.value }
		guard let server else { return nil }
		let attempt = Task { () -> RemoteLink? in
			defer { signingIn = nil }
			do {
				let fresh = try await ServerConnector.open(server, password: nil, project: project)
				link = fresh
				return fresh
			} catch is CancellationError {
				return nil
			} catch {
				show(error.localizedDescription, isError: true)
				return nil
			}
		}
		signingIn = attempt
		return await attempt.value
	}

	private func nodes(_ entries: [RemoteLink.Entry], in folder: String) -> [Node] {
		entries.map { Node(name: $0.name, path: (folder == "/" ? "" : folder) + "/" + $0.name, isFolder: $0.isFolder) }
	}

	private func show(_ text: String, isError: Bool = false) {
		message.stringValue = text
		message.textColor = isError ? .systemRed : .secondaryLabelColor
	}

	@objc private func refresh(_ sender: Any?) {
		guard server != nil else { return }
		if link?.isRunning == true { reloadTree() } else { connect() }
	}

	/// Reads the folders again, keeping the expanded ones open.
	private func reloadTree() {
		let token = connects
		Task {
			guard let link = await ensureLink() else { return }
			let open = expandedPaths(top)
			guard let entries = await link.list(root), token == connects else { return }
			top = nodes(entries, in: root)
			outline.reloadData()
			await expand(top, open, link)
			updateWidth()
		}
	}

	private func expandedPaths(_ nodes: [Node]) -> Set<String> {
		var open = Set<String>()
		for node in nodes where outline.isItemExpanded(node) {
			open.insert(node.path)
			open.formUnion(expandedPaths(node.children ?? []))
		}
		return open
	}

	private func expand(_ nodes: [Node], _ open: Set<String>, _ link: RemoteLink) async {
		for node in nodes where node.isFolder && open.contains(node.path) {
			guard let entries = await link.list(node.path) else { continue }
			node.children = self.nodes(entries, in: node.path)
			outline.reloadItem(node, reloadChildren: true)
			outline.expandItem(node)
			await expand(node.children ?? [], open, link)
		}
	}

	@objc private func disconnect(_ sender: Any?) {
		connects += 1
		signingIn?.cancel()
		signingIn = nil
		link?.close()
		link = nil
		server = nil
		top = []
		outline.reloadData()
		show("")
		tree.isHidden = true
	}

	@objc private func openTerminal(_ sender: Any?) {
		guard let server else { return }
		openTerminal(for: server)
	}

	private func openTerminal(for server: RemoteServer) {
		ServerConnector.openTerminal(server, project: project, window: view.window)
	}

	// MARK: Outline

	func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
		if let node = item as? Node { return node.children?.count ?? 0 }
		return top.count
	}

	func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
		if let node = item as? Node, let children = node.children { return children[index] }
		return top[index]
	}

	func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
		(item as? Node)?.isFolder == true
	}

	func outlineViewItemWillExpand(_ notification: Notification) {
		guard let node = notification.userInfo?["NSObject"] as? Node, node.children == nil, !node.loading else { return }
		node.loading = true
		Task {
			let entries = await ensureLink()?.list(node.path)
			node.loading = false
			guard let entries else { return show(Strings.server.unreadableFolder(folder: node.path), isError: true) }
			node.children = nodes(entries, in: node.path)
			outline.reloadItem(node, reloadChildren: true)
			updateWidth()
		}
	}

	func outlineViewItemDidExpand(_ notification: Notification) { updateWidth() }
	func outlineViewItemDidCollapse(_ notification: Notification) { updateWidth() }

	func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
		guard let node = item as? Node else { return nil }
		let image = NSImageView(image: NSImage.symbol(node.isFolder ? "folder.fill" : "doc.text", nil))
		image.symbolConfiguration = .init(pointSize: 16, weight: .regular)
		image.contentTintColor = node.isFolder ? .systemBlue : .secondaryLabelColor
		image.widthAnchor.constraint(equalToConstant: Self.iconSize).isActive = true
		let label = NSTextField(labelWithString: node.name)
		label.font = .systemFont(ofSize: 13)
		label.lineBreakMode = .byClipping
		label.usesSingleLineMode = true
		label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		let stack = NSStackView(views: [image, label])
		stack.spacing = 6
		stack.translatesAutoresizingMaskIntoConstraints = false
		let cell = NSTableCellView()
		cell.textField = label
		cell.addSubview(stack)
		NSLayoutConstraint.activate([
			stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
			stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
		])
		cell.toolTip = node.path
		return cell
	}

	private func updateWidth() {
		var widest: CGFloat = 0
		let font = NSFont.systemFont(ofSize: 13)
		for row in 0..<outline.numberOfRows {
			guard let node = outline.item(atRow: row) as? Node else { continue }
			let indent = CGFloat(outline.level(forItem: node) + 1) * outline.indentationPerLevel
			widest = max(widest, indent + Self.iconSize + 6 + ceil((node.name as NSString).size(withAttributes: [.font: font]).width) + 24)
		}
		let column = outline.tableColumns[0]
		let width = max(widest, scroll.contentSize.width)
		column.minWidth = width
		column.width = width
	}

	// MARK: Menu

	private var clicked: Node? {
		let row = outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
		return outline.item(atRow: row) as? Node
	}

	func menuNeedsUpdate(_ menu: NSMenu) {
		menu.removeAllItems()
		guard let node = clicked else { return }
		func add(_ title: String, _ action: Selector) { menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self }
		if node.isFolder {
			add(Strings.server.syncRsync.withEllipsis, #selector(sync(_:)))
		} else {
			add(Strings.server.compareWithLocal.withEllipsis, #selector(compare(_:)))
			add(Strings.server.downloadToLocal, #selector(download(_:)))
			add(Strings.server.uploadFromLocal, #selector(upload(_:)))
		}
		menu.addItem(.separator())
		add(Strings.server.copyRemotePath, #selector(copyPath(_:)))
	}

	@objc private func copyPath(_ sender: Any?) {
		guard let node = clicked else { return }
		NSPasteboard.general.clearContents()
		NSPasteboard.general.setString(node.path, forType: .string)
	}

	// MARK: Files

	/// The local file a remote one is mapped to, nil when it would lie outside the local folder.
	private func localURL(of node: Node) -> URL? {
		guard let server, node.path.hasPrefix(root == "/" ? "/" : root + "/") else { return nil }
		let relative = String(node.path.dropFirst(root == "/" ? 1 : root.count + 1))
		let folder = server.localFolderURL(in: project.url)
		let url = folder.appendingPathComponent(relative).standardizedFileURL
		let inside = url.path.hasPrefix(folder.path == "/" ? "/" : folder.path + "/")
		// A link inside the folder must not lead out of it.
		let resolved = url.deletingLastPathComponent().resolvingSymlinksInPath().path
		let base = folder.resolvingSymlinksInPath().path
		return inside && (resolved == base || resolved.hasPrefix(base + "/")) ? url : nil
	}

	private func text(_ data: Data) -> String? {
		data.contains(0) ? nil : String(data: data, encoding: .utf8)
	}

	@objc private func compare(_ sender: Any?) {
		guard project.isTrusted, let node = clicked else { return }
		// A double click opens a folder and compares a file.
		if node.isFolder { return outline.isItemExpanded(node) ? outline.collapseItem(node) : outline.expandItem(node) }
		guard let local = localURL(of: node), FileManager.default.fileExists(atPath: local.path) else {
			return alert(Strings.server.noLocalFile(name: node.name))
		}
		Task {
			guard let link = await ensureLink() else { return }
			guard let remote = await link.read(node.path), let remoteText = text(remote),
			      let data = BoundedRead.data(local, limit: 16 << 20), let localText = text(data) else {
				return alert(Strings.server.notComparable(name: node.name))
			}
			let window = CompareWindow(title: node.name, old: remoteText, new: localText,
			                           oldLabel: Strings.server.onServer, newLabel: Strings.server.local)
			window.onClose = { [weak self, weak window] in self?.compareWindows.removeAll { $0 === window } }
			compareWindows.append(window)
		}
	}

	@objc private func download(_ sender: Any?) {
		guard project.isTrusted, let node = clicked, !node.isFolder else { return }
		guard let local = localURL(of: node) else { return alert(Strings.server.noLocalFile(name: node.name)) }
		let exists = FileManager.default.fileExists(atPath: local.path)
		confirm(exists ? Strings.server.replaceLocalQuestion(name: node.name) : nil, detail: nil, button: Strings.server.downloadToLocal) { [self] in
			Task {
				guard let link = await ensureLink(), let data = await link.read(node.path, limit: 256 << 20) else {
					return alert(Strings.server.notComparable(name: node.name))
				}
				do {
					try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
					try data.write(to: local, options: .atomic)
				} catch {
					alert(error.localizedDescription)
				}
			}
		}
	}

	@objc private func upload(_ sender: Any?) {
		guard project.isTrusted, let node = clicked, !node.isFolder, let server else { return }
		guard let local = localURL(of: node), let data = BoundedRead.data(local, limit: 256 << 20) else {
			return alert(Strings.server.noLocalFile(name: node.name))
		}
		confirm(Strings.server.replaceRemoteQuestion(name: node.name),
		        detail: server.production ? Strings.server.productionWrites : nil, button: Strings.server.uploadFromLocal) { [self] in
			Task {
				guard let link = await ensureLink() else { return }
				if await !link.write(node.path, data) { alert(Strings.server.uploadFailed(name: node.name)) }
			}
		}
	}

	// MARK: rsync

	@objc private func sync(_ sender: Any?) {
		guard project.isTrusted, let node = clicked, node.isFolder, let server, let login else { return }
		guard let local = localURL(of: node) else { return alert(Strings.server.noLocalFile(name: node.name)) }
		guard let rsync = Self.findRsync() else { return alert(Strings.server.rsyncMissing) }
		let direction = NSPopUpButton()
		direction.addItems(withTitles: [Strings.server.rsyncUpload, Strings.server.rsyncDownload])
		let delete = NSButton(checkboxWithTitle: Strings.server.rsyncDelete, target: nil, action: nil)
		let excludes = NSTextField(string: UserDefaults.standard.string(forKey: Self.excludesKey) ?? Self.defaultExcludes)
		let label = NSTextField(labelWithString: Strings.server.rsyncExclude.label)
		let stack = NSStackView(views: [direction, delete, label, excludes])
		stack.orientation = .vertical
		stack.alignment = .leading
		stack.spacing = 8
		stack.frame = NSRect(x: 0, y: 0, width: 360, height: 110)
		excludes.widthAnchor.constraint(equalToConstant: 360).isActive = true
		let alert = NSAlert()
		alert.messageText = Strings.server.rsyncTitle(folder: node.path)
		alert.informativeText = local.path
		alert.accessoryView = stack
		alert.addButton(withTitle: Strings.server.rsyncPreview)
		alert.addButton(withTitle: Strings.server.rsyncRun)
		alert.addButton(withTitle: Strings.common.cancel)
		guard let window = view.window else { return }
		alert.beginSheetModal(for: window) { [self] response in
			guard response != .alertThirdButtonReturn, response != .cancel else { return }
			let upload = direction.indexOfSelectedItem == 0
			let dry = response == .alertFirstButtonReturn
			let skip = excludes.stringValue
			UserDefaults.standard.set(skip, forKey: Self.excludesKey)
			let start = { [self] in
				runRsync(rsync, node: node, local: local, upload: upload, dry: dry, delete: delete.state == .on,
				         excludes: skip, server: server, login: login)
			}
			// A run that writes to a production server asks again, the preview changes nothing.
			if !dry && (delete.state == .on || upload && server.production) {
				let target = upload ? server.name : local.lastPathComponent
				confirm(delete.state == .on ? Strings.server.rsyncDeleteQuestion(name: target) : Strings.server.rsyncProductionQuestion(name: server.name),
				        detail: delete.state == .on ? Strings.server.rsyncDeleteInfo : Strings.server.productionWrites,
				        button: Strings.server.rsyncRun, then: start)
			} else {
				start()
			}
		}
	}

	private func runRsync(_ rsync: String, node: Node, local: URL, upload: Bool, dry: Bool, delete: Bool, excludes: String,
	                      server: RemoteServer, login: RemoteServer) {
		guard let terminal = (view.window?.delegate as? DocumentWindow)?.showTerminal() else { return }
		try? FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
		let socket = link?.isRunning == true ? link?.socketPath : nil
		let remote = RemoteLink.rsyncTarget(login, path: node.path + "/")
		let near = local.path + "/"
		var arguments = ["-avz", "-e", RemoteLink.rsyncShell(login, socket: socket)]
		if dry { arguments.append("-n") }
		if delete { arguments.append("--delete") }
		for pattern in excludes.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !pattern.isEmpty {
			arguments.append("--exclude=" + pattern)
		}
		arguments += upload ? [near, remote] : [remote, near]
		let title = "rsync " + server.name + (dry ? " (" + Strings.server.rsyncPreview + ")" : "")
		Task {
			let (_, environment) = await ToolsModel.shared.processEnvironment()
			terminal.run(ProjectRun.Command(title: title, executable: rsync, arguments: arguments, directory: project.url),
			             environment: environment)
			terminal.focus()
		}
	}

	/// The `rsync` found on the search path, or the system's.
	private static func findRsync() -> String? {
		let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
		let folders = ["/opt/homebrew/bin", "/usr/local/bin"] + path.split(separator: ":").map(String.init) + ["/usr/bin"]
		return folders.map { $0 + "/rsync" }.first { FileManager.default.isExecutableFile(atPath: $0) }
	}

	// MARK: Alerts

	private func alert(_ text: String) {
		guard let window = view.window else { return }
		let alert = NSAlert()
		alert.messageText = text
		alert.beginSheetModal(for: window)
	}

	/// Runs `then` after the user confirmed. nil `question` runs it at once.
	private func confirm(_ question: String?, detail: String?, button: String, then: @escaping () -> Void) {
		guard let question, let window = view.window else { return then() }
		let alert = NSAlert()
		alert.messageText = question
		alert.informativeText = detail ?? ""
		alert.addButton(withTitle: button).keyEquivalent = ""
		alert.addButton(withTitle: Strings.common.cancel).keyEquivalent = "\r"
		alert.beginSheetModal(for: window) { response in
			if response == .alertFirstButtonReturn { then() }
		}
	}
}
