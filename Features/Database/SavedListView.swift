import AppKit
import MinorUI

/// Where a saved item lives: for all projects, or in the project's `.minoride/local.json`.
enum SavedScope: Equatable, Sendable {
	case global
	case project(URL)
}

/// The “Available In” pop-up of the database and server sheets. The project's settings are
/// not read in Restricted Mode, so the project choice needs a trusted project.
@MainActor
final class ScopePicker {
	let popup = NSPopUpButton()
	private let project: Project

	/// `current` nil (a new item) picks the project when it is trusted.
	init(project: Project, current: SavedScope?) {
		self.project = project
		popup.autoenablesItems = false
		popup.addItem(withTitle: Strings.savedList.allProjects)
		popup.addItem(withTitle: Strings.savedList.onlyProject(project: project.name))
		if !project.isTrusted {
			popup.lastItem?.isEnabled = false
			popup.lastItem?.toolTip = Strings.savedList.trustToSave
		}
		let inProject = current.map { $0 != .global } ?? project.isTrusted
		popup.selectItem(at: inProject ? 1 : 0)
	}

	var scope: SavedScope {
		popup.indexOfSelectedItem == 1 && project.isTrusted ? .project(project.url) : .global
	}
}

/// One row of a `SavedListView`.
struct SavedRow {
	let id: UUID
	let name: String
	let detail: String
	let symbol: String
	let production: Bool
	let scope: SavedScope
}

/// What a `SavedListView` lists and how it adds, edits and deletes items.
struct SavedList {
	let load: @MainActor (Project) -> [SavedRow]
	let didChange: Notification.Name
	let add: @MainActor (NSWindow, Project) -> Void
	let edit: @MainActor (SavedRow, NSWindow, Project) -> Void
	let delete: @MainActor (SavedRow) async throws -> Void
	let label: String
	let addTitle: String
	let deleteTitle: String
	let deleteText: String
	let emptyTitle: String
	let emptyText: String
	/// What a double click does instead of editing, false when the item cannot be opened.
	var open: (@MainActor (SavedRow) -> Bool)?
	var openTitle = ""
	/// A second menu item acting on a row, after the one that opens it.
	var extra: (@MainActor (SavedRow) -> Void)?
	var extraTitle = ""

	/// The project's own items first (only in a trusted project), then those for all projects.
	@MainActor static func scopes(_ project: Project) -> [SavedScope] {
		project.isTrusted ? [.project(project.url), .global] : [.global]
	}
}

/// Saved items (databases, servers) in the right panel: add, edit and delete them.
/// Items are shared by all windows (stored outside projects).
@MainActor
final class SavedListView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
	private let list: SavedList
	private let project: Project
	private var rows: [SavedRow] = []
	private let table = Table()
	private let scroll = NSScrollView()
	private let header = NSStackView()
	private var empty: NSView?

	init(_ list: SavedList, project: Project) {
		self.list = list
		self.project = project
		super.init(frame: .zero)
		let column = NSTableColumn(identifier: .init("db"))
		table.addTableColumn(column)
		table.headerView = nil
		table.style = .inset
		MinorMetrics.twoLineList.apply(to: table)
		table.dataSource = self
		table.delegate = self
		table.target = self
		table.doubleAction = #selector(activate(_:))
		table.setAccessibilityLabel(list.label)
		let menu = NSMenu()
		menu.delegate = self
		table.menu = menu
		scroll.documentView = table
		scroll.hasVerticalScroller = true
		scroll.autohidesScrollers = true
		scroll.drawsBackground = false

		table.onDelete = { [weak self] in self?.delete(nil) }

		let title = NSTextField(labelWithString: list.label)
		title.font = .systemFont(ofSize: 13, weight: .semibold)
		title.lineBreakMode = .byTruncatingTail
		title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		let add = addButton(title: Strings.common.add)
		add.image = NSImage.symbol("plus", nil)
		add.imagePosition = .imageLeading
		add.toolTip = list.addTitle
		add.setAccessibilityLabel(list.addTitle)
		header.setViews([title], in: .leading)
		header.setViews([add], in: .trailing)
		header.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 2, right: 10)

		for v in [header, scroll] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			addSubview(v)
		}
		NSLayoutConstraint.activate([
			header.topAnchor.constraint(equalTo: topAnchor),
			header.leadingAnchor.constraint(equalTo: leadingAnchor),
			header.trailingAnchor.constraint(equalTo: trailingAnchor),
			scroll.topAnchor.constraint(equalTo: header.bottomAnchor),
			scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
			scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
			scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
		])
		NotificationCenter.default.addObserver(self, selector: #selector(reload), name: list.didChange, object: nil)
		project.onTrustChange.append { [weak self] in self?.reload() }
		reload()
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }

	@objc private func reload() {
		let selected = clicked?.id
		rows = list.load(project)
		table.reloadData()
		if let selected, let row = rows.firstIndex(where: { $0.id == selected }) {
			table.selectRowIndexes([row], byExtendingSelection: false)
		}
		scroll.isHidden = rows.isEmpty
		header.isHidden = rows.isEmpty
		empty?.removeFromSuperview()
		empty = nil
		guard rows.isEmpty else { return }
		let button = addButton(title: list.addTitle)
		let state = PanelView.emptyState(title: list.emptyTitle, text: list.emptyText, button: button)
		state.translatesAutoresizingMaskIntoConstraints = false
		addSubview(state)
		NSLayoutConstraint.activate([
			state.centerXAnchor.constraint(equalTo: centerXAnchor),
			state.centerYAnchor.constraint(equalTo: centerYAnchor),
			state.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
		])
		empty = state
	}

	private func addButton(title: String) -> NSButton {
		let button = NSButton(title: title, target: self, action: #selector(add(_:)))
		button.bezelColor = .controlAccentColor
		return button
	}

	/// The right-clicked row, else the selected one.
	private var clicked: SavedRow? {
		let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
		return rows.indices.contains(row) ? rows[row] : nil
	}

	@objc private func add(_ sender: Any?) {
		guard let window else { return }
		list.add(window, project)
	}

	@objc private func activate(_ sender: Any?) {
		guard let c = clicked else { return }
		if list.open?(c) != true { edit(sender) }
	}

	@objc private func runExtra(_ sender: Any?) {
		guard let c = clicked else { return }
		list.extra?(c)
	}

	@objc private func edit(_ sender: Any?) {
		guard let window, let c = clicked else { return }
		list.edit(c, window, project)
	}

	@objc private func delete(_ sender: Any?) {
		guard let c = clicked else { return }
		confirmDelete(c)
	}

	@objc private func trashClicked(_ sender: NSButton) {
		let row = table.row(for: sender)
		if rows.indices.contains(row) { confirmDelete(rows[row]) }
	}

	private func confirmDelete(_ c: SavedRow) {
		guard let window else { return }
		let alert = NSAlert()
		alert.messageText = Strings.savedList.deleteConfirmation(name: c.name)
		alert.informativeText = list.deleteText
		alert.addButton(withTitle: Strings.savedList.delete).hasDestructiveAction = true
		alert.addButton(withTitle: Strings.common.cancel)
		let list = list
		alert.beginSheetModal(for: window) { response in
			guard response == .alertFirstButtonReturn else { return }
			Task { @MainActor in
				do {
					try await list.delete(c)
				} catch {
					NSAlert(error: error).beginSheetModal(for: window, completionHandler: nil)
				}
			}
		}
	}

	// MARK: Menu

	func menuNeedsUpdate(_ menu: NSMenu) {
		menu.removeAllItems()
		if clicked != nil {
			if list.open != nil {
				menu.addItem(withTitle: list.openTitle, action: #selector(activate(_:)), keyEquivalent: "").target = self
			}
			if list.extra != nil {
				menu.addItem(withTitle: list.extraTitle, action: #selector(runExtra(_:)), keyEquivalent: "").target = self
			}
			menu.addItem(withTitle: Strings.savedList.edit, action: #selector(edit(_:)), keyEquivalent: "").target = self
			menu.addItem(withTitle: Strings.savedList.delete.withEllipsis, action: #selector(delete(_:)), keyEquivalent: "").target = self
			menu.addItem(.separator())
		}
		menu.addItem(withTitle: list.addTitle, action: #selector(add(_:)), keyEquivalent: "").target = self
	}

	// MARK: Table

	func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		let c = rows[row]
		let icon = NSImageView(image: NSImage.symbol(c.symbol, nil))
		icon.contentTintColor = c.production ? .systemRed : .secondaryLabelColor
		let name = NSTextField(labelWithString: c.name)
		name.font = MinorMetrics.twoLineList.font
		name.lineBreakMode = .byTruncatingTail
		var detail = c.detail
		if c.scope != .global { detail = Strings.savedList.thisProject + " · " + detail }
		if c.production { detail = Strings.savedList.production + " · " + detail }
		let summary = NSTextField(labelWithString: detail)
		summary.font = MinorMetrics.detailFont
		summary.textColor = c.production ? .systemRed : .secondaryLabelColor
		summary.lineBreakMode = .byTruncatingMiddle
		let text = NSStackView(views: [name, summary])
		text.orientation = .vertical
		text.alignment = .leading
		text.spacing = 0
		let trash = NSButton(image: NSImage.symbol("trash", list.deleteTitle), target: self, action: #selector(trashClicked(_:)))
		trash.isBordered = false
		trash.symbolConfiguration = .init(pointSize: 14, weight: .regular)
		trash.contentTintColor = .systemRed
		trash.toolTip = list.deleteTitle
		let cell = Cell(trash: trash)
		cell.textField = name
		cell.imageView = icon
		let row = NSStackView(views: [icon, text])
		row.spacing = 6
		row.translatesAutoresizingMaskIntoConstraints = false
		cell.addSubview(row)
		trash.translatesAutoresizingMaskIntoConstraints = false
		cell.addSubview(trash)
		NSLayoutConstraint.activate([
			row.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
			row.trailingAnchor.constraint(lessThanOrEqualTo: trash.leadingAnchor, constant: -4),
			trash.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
			trash.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
			trash.widthAnchor.constraint(equalToConstant: 24),
			row.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
			icon.widthAnchor.constraint(equalToConstant: MinorMetrics.iconSize),
		])
		text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		cell.setAccessibilityLabel(c.name + ", " + detail)
		cell.setAccessibilityCustomActions([NSAccessibilityCustomAction(name: list.deleteTitle) { [weak self] in
			self?.confirmDelete(c)
			return true
		}])
		return cell
	}
}

extension SavedListView {
	/// ⌫ removes the selected row, as the trash button under the mouse does.
	private final class Table: NSTableView {
		var onDelete: (() -> Void)?

		override func keyDown(with event: NSEvent) {
			guard event.specialKey == .delete || event.specialKey == .deleteForward, selectedRow >= 0 else {
				return super.keyDown(with: event)
			}
			onDelete?()
		}
	}

	/// A row that shows its trash button under the mouse.
	private final class Cell: NSTableCellView {
		private let trash: NSButton

		init(trash: NSButton) {
			self.trash = trash
			super.init(frame: .zero)
			trash.alphaValue = 0
			addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
			                               owner: self))
		}

		@available(*, unavailable)
		required init?(coder: NSCoder) { fatalError("not supported") }

		override func updateTrackingAreas() {
			super.updateTrackingAreas()
			// Scrolling and reloads move rows under a still mouse without enter or exit events.
			trash.alphaValue = isUnderMouse ? 1 : 0
		}

		override func mouseEntered(with event: NSEvent) { trash.alphaValue = 1 }
		override func mouseExited(with event: NSEvent) { trash.alphaValue = 0 }
	}
}

extension SavedList {
	@MainActor static let databases = SavedList(
		load: { project in
			scopes(project).flatMap { scope in
				Databases.store(scope).load().map {
					SavedRow(id: $0.id, name: $0.name, detail: $0.summary,
					         symbol: $0.kind.isNetwork ? "cylinder.split.1x2" : "doc", production: $0.production, scope: scope)
				}
			}
		},
		didChange: .databasesDidChange,
		add: { DatabaseSheet.present(on: $0, project: $1) },
		edit: { row, window, project in
			if let c = Databases.store(row.scope).load().first(where: { $0.id == row.id }) {
				DatabaseSheet.present(on: window, project: project, editing: c, in: row.scope)
			}
		},
		delete: { row in
			if let c = Databases.store(row.scope).load().first(where: { $0.id == row.id }) {
				try await Databases.delete(c, in: row.scope)
			}
		},
		label: Strings.savedList.databases,
		addTitle: Strings.database.addDatabase.withEllipsis,
		deleteTitle: Strings.savedList.deleteDatabase,
		deleteText: Strings.savedList.deleteDatabaseInfo,
		emptyTitle: Strings.panel.noDatabases,
		emptyText: Strings.panel.databasesEmpty,
		openTitle: Strings.database.connect)

	@MainActor static let servers = SavedList(
		load: { project in
			let all = scopes(project).flatMap { Servers.store($0).load() }
			return scopes(project).flatMap { scope in
				Servers.store(scope).load().map { server in
					let linked = server.sshID == nil ? nil : server.endpoint(among: all)
					let symbol = switch server.kind {
					case .ssh: "terminal"
					case .sftp: "externaldrive.connected.to.line.below"
					}
					return SavedRow(id: server.id, name: server.name, detail: server.summary(linked: linked), symbol: symbol,
					                production: server.production, scope: scope)
				}
			}
		},
		didChange: .serversDidChange,
		add: { ServerSheet.present(on: $0, project: $1) },
		edit: { row, window, project in
			if let s = Servers.store(row.scope).load().first(where: { $0.id == row.id }) {
				ServerSheet.present(on: window, project: project, editing: s, in: row.scope)
			}
		},
		delete: { row in
			if let s = Servers.store(row.scope).load().first(where: { $0.id == row.id }) {
				try await Servers.delete(s, in: row.scope)
			}
		},
		label: Strings.savedList.servers,
		addTitle: Strings.server.addServer.withEllipsis,
		deleteTitle: Strings.savedList.deleteServer,
		deleteText: Strings.savedList.deleteServerInfo,
		emptyTitle: Strings.panel.noServers,
		emptyText: Strings.panel.serversEmpty)
}
