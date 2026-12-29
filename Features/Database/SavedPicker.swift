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

/// One item of a `SavedPicker`.
struct SavedRow: Equatable {
	let id: UUID
	let name: String
	let detail: String
	let symbol: String
	let production: Bool
	let scope: SavedScope
}

/// What a `SavedPicker` offers and how it adds and edits items.
struct SavedList {
	let load: @MainActor (Project) -> [SavedRow]
	let didChange: Notification.Name
	let add: @MainActor (NSWindow, Project) -> Void
	let edit: @MainActor (SavedRow, NSWindow, Project) -> Void
	/// Distinguishes the lists in the preference remembering the chosen item of each project.
	let key: String
	let label: String
	let placeholder: String
	let addTitle: String
	let emptyTitle: String
	let emptyText: String
	let symbol: String

	/// The project's own items first (only in a trusted project), then those for all projects.
	@MainActor static func scopes(_ project: Project) -> [SavedScope] {
		project.isTrusted ? [.project(project.url), .global] : [.global]
	}

	/// Removes a saved item once the user confirmed it in an alert on `window`, then calls `done`.
	@MainActor static func confirmRemoval(of name: String, explanation: String, on window: NSWindow,
	                                      remove: @escaping @MainActor () async throws -> Void,
	                                      done: @escaping @MainActor () -> Void) {
		let alert = NSAlert()
		alert.messageText = Strings.savedList.deleteConfirmation(name: name)
		alert.informativeText = explanation
		alert.addButton(withTitle: Strings.savedList.delete).hasDestructiveAction = true
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { response in
			guard response == .alertFirstButtonReturn else { return }
			Task { @MainActor in
				do {
					try await remove()
					done()
				} catch {
					NSAlert(error: error).beginSheetModal(for: window, completionHandler: nil)
				}
			}
		}
	}
}

/// Saved items (databases, servers) of the right panel: a pop-up to choose one with a button
/// that adds another, the buttons acting on the chosen one and, below, what it shows.
/// Items are shared by all windows (stored outside projects).
@MainActor
final class SavedPicker: NSView {
	private let list: SavedList
	private let project: Project
	private let content: NSView
	private var rows: [SavedRow] = []
	private let popup = NSPopUpButton()
	private let actions = NSStackView()
	/// The buttons of `actions` that need a chosen item.
	private var selectionButtons: [NSButton] = []
	private var empty: NSView?
	private(set) var selected: SavedRow?
	/// The item chosen last time was looked for, once per picker.
	private var restored = false
	private static let selectionKey = "SavedSelection"
	/// The user chose an item, or the chosen one is gone (nil).
	var onPick: ((SavedRow?) -> Void)?
	/// The saved items were read again and the chosen one is still there.
	var onReload: ((SavedRow) -> Void)?

	/// `buttons` act on the chosen item, the button editing its settings goes after the first.
	init(_ list: SavedList, project: Project, buttons: [NSButton], content: NSView) {
		self.list = list
		self.project = project
		self.content = content
		super.init(frame: .zero)

		popup.target = self
		popup.action = #selector(picked(_:))
		popup.setAccessibilityLabel(list.label)
		(popup.cell as? NSPopUpButtonCell)?.lineBreakMode = .byTruncatingTail
		popup.setContentHuggingPriority(.defaultLow, for: .horizontal)
		popup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		let edit = Self.button("gearshape", Strings.savedList.edit, target: self, action: #selector(edit(_:)))
		edit.identifier = .init("editSaved")
		var all = buttons
		all.insert(edit, at: min(1, all.count))
		actions.setViews(all, in: .leading)
		actions.addView(Self.button("plus", list.addTitle, target: self, action: #selector(add(_:))), in: .trailing)
		actions.spacing = 2
		selectionButtons = all

		for v in [popup, actions, content] {
			v.translatesAutoresizingMaskIntoConstraints = false
			addSubview(v)
		}
		NSLayoutConstraint.activate([
			popup.topAnchor.constraint(equalTo: topAnchor, constant: 8),
			popup.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
			popup.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
			actions.topAnchor.constraint(equalTo: popup.bottomAnchor, constant: 4),
			actions.leadingAnchor.constraint(equalTo: popup.leadingAnchor),
			actions.trailingAnchor.constraint(equalTo: popup.trailingAnchor),
			content.topAnchor.constraint(equalTo: actions.bottomAnchor, constant: 4),
			content.leadingAnchor.constraint(equalTo: leadingAnchor),
			content.trailingAnchor.constraint(equalTo: trailingAnchor),
			content.bottomAnchor.constraint(equalTo: bottomAnchor),
		])
		NotificationCenter.default.addObserver(self, selector: #selector(reload), name: list.didChange, object: nil)
		project.onTrustChange.append { [weak self] in self?.reload() }
		reload()
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }

	/// A small borderless button that is highlighted under the mouse.
	static func button(_ symbol: String, _ label: String, target: AnyObject, action: Selector) -> NSButton {
		let button = NSButton(image: NSImage.symbol(symbol, label), target: target, action: action)
		button.bezelStyle = .accessoryBarAction
		button.showsBorderOnlyWhileMouseInside = true
		button.symbolConfiguration = .init(pointSize: 12, weight: .regular)
		button.toolTip = label
		button.widthAnchor.constraint(equalToConstant: 28).isActive = true
		button.heightAnchor.constraint(equalToConstant: 22).isActive = true
		return button
	}

	func row(_ id: UUID, in scope: SavedScope) -> SavedRow? { rows.first { $0.id == id && $0.scope == scope } }

	/// Chooses `row` in the pop-up without reporting it, nil for none.
	func select(_ row: SavedRow?) {
		selected = row
		popup.selectItem(at: row.flatMap { rows.firstIndex(of: $0) }.map { $0 + 1 } ?? 0)
		popup.toolTip = row.map { $0.name + "\n" + $0.detail }
		selectionButtons.forEach { $0.isHidden = row == nil }
		content.isHidden = row == nil
	}

	@objc private func reload() {
		let previous = selected
		rows = list.load(project)
		popup.removeAllItems()
		let menu = popup.menu
		let none = NSMenuItem(title: list.placeholder, action: nil, keyEquivalent: "")
		none.isHidden = true
		menu?.addItem(none)
		// Items are added to the menu, a pop-up button would merge equal names.
		for row in rows {
			let title = row.production ? row.name + " · " + Strings.savedList.production : row.name
			let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
			MenuIcons.show(NSImage.symbol(row.symbol, nil), on: item)
			if row.production {
				item.image = item.image?.withSymbolConfiguration(.init(paletteColors: [.systemRed]))
			}
			item.subtitle = row.scope == .global ? row.detail : Strings.savedList.thisProject + " · " + row.detail
			menu?.addItem(item)
		}
		// An edit may have moved the item between the project and all projects.
		let current = previous.flatMap { old in
			rows.first { $0.id == old.id && $0.scope == old.scope } ?? rows.first { $0.id == old.id }
		}
		select(current)
		popup.isHidden = rows.isEmpty
		actions.isHidden = rows.isEmpty
		defer { restore() } // a project trusted only now
		empty?.removeFromSuperview()
		empty = nil
		if let current {
			onReload?(current)
		} else if previous != nil {
			onPick?(nil)
		}
		guard rows.isEmpty else { return }
		let button = NSButton(title: list.addTitle, target: self, action: #selector(add(_:)))
		button.bezelColor = .controlAccentColor
		button.image = NSImage.symbol("plus", nil)
		button.imagePosition = .imageLeading
		let state = PanelView.emptyState(title: list.emptyTitle, text: list.emptyText, symbol: list.symbol, button: button)
		state.translatesAutoresizingMaskIntoConstraints = false
		addSubview(state)
		NSLayoutConstraint.activate([
			state.centerXAnchor.constraint(equalTo: centerXAnchor),
			state.centerYAnchor.constraint(equalTo: centerYAnchor),
			state.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
		])
		empty = state
	}

	override func viewDidMoveToWindow() {
		super.viewDidMoveToWindow()
		restore()
	}

	override func viewDidUnhide() {
		super.viewDidUnhide()
		restore()
	}

	/// Forgets the chosen item, the user closed it.
	func forget() {
		remember(nil)
		select(nil)
	}

	/// Opens the item chosen last time once the panel shows, in a trusted project only. A production
	/// one is only selected in the pop-up, choosing it there connects.
	private func restore() {
		// Later, so the window is laid out and `onPick` is set.
		DispatchQueue.main.async { [weak self] in
			guard let self, !restored, window != nil, !isHiddenOrHasHiddenAncestor, project.isTrusted, onPick != nil,
			      selected == nil else { return }
			restored = true
			let all = UserDefaults.standard.dictionary(forKey: Self.selectionKey) as? [String: String]
			guard let last = all?[memoryKey], let index = rows.firstIndex(where: { Self.memory($0) == last }) else { return }
			if rows[index].production {
				popup.selectItem(at: index + 1)
			} else {
				select(rows[index])
				onPick?(rows[index])
			}
		}
	}

	private var memoryKey: String { list.key + "|" + ProjectTrust.key(project.url) }

	private static func memory(_ row: SavedRow) -> String {
		(row.scope == .global ? "global:" : "project:") + row.id.uuidString
	}

	private func remember(_ row: SavedRow?) {
		var all = UserDefaults.standard.dictionary(forKey: Self.selectionKey) ?? [:]
		all[memoryKey] = row.map(Self.memory)
		UserDefaults.standard.set(all, forKey: Self.selectionKey)
	}

	@objc private func picked(_ sender: Any?) {
		let index = popup.indexOfSelectedItem - 1
		guard rows.indices.contains(index) else { return }
		restored = true
		remember(rows[index])
		select(rows[index])
		onPick?(rows[index])
	}

	@objc private func add(_ sender: Any?) {
		guard let window else { return }
		list.add(window, project)
	}

	@objc private func edit(_ sender: Any?) {
		guard let window, let selected else { return }
		list.edit(selected, window, project)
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
		key: "database",
		label: Strings.savedList.databases,
		placeholder: Strings.savedList.chooseDatabase,
		addTitle: Strings.database.addDatabase.withEllipsis,
		emptyTitle: Strings.panel.noDatabases,
		emptyText: Strings.panel.databasesEmpty,
		symbol: "cylinder.split.1x2")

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
		key: "server",
		label: Strings.savedList.servers,
		placeholder: Strings.savedList.chooseServer,
		addTitle: Strings.server.addServer.withEllipsis,
		emptyTitle: Strings.panel.noServers,
		emptyText: Strings.panel.serversEmpty,
		symbol: "server.rack")
}
