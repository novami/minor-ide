import AppKit
import MinorUI

extension Notification.Name {
	/// Posted on the main thread after a saved server was added, changed or deleted.
	static let serversDidChange = Notification.Name("MinorIDE.serversDidChange")
}

/// Saving and deleting servers: the settings file without passwords, the password in the
/// Keychain (see `SavedSecrets`).
enum Servers {
	static let global = ServerStore()

	static func store(_ scope: SavedScope) -> ServerStore {
		switch scope {
		case .global: global
		case .project(let url): ServerStore(project: url)
		}
	}

	/// Saves into `scope`. `old` is where the server was, it moves out of there.
	static func save(_ server: RemoteServer, password: String?, in scope: SavedScope, from old: SavedScope?) async throws {
		try await SavedSecrets.store(password, server.passwordID, in: scope, from: old)
		try store(scope).save(server)
		if let old, old != scope {
			try store(old).remove(id: server.id)
			try await SavedSecrets.remove(server.passwordID, in: old)
		}
		NotificationCenter.default.post(name: .serversDidChange, object: nil)
	}

	static func delete(_ server: RemoteServer, in scope: SavedScope) async throws {
		try store(scope).remove(id: server.id)
		NotificationCenter.default.post(name: .serversDidChange, object: nil)
		try await SavedSecrets.remove(server.passwordID, in: scope)
	}

	static func password(_ server: RemoteServer, in scope: SavedScope) async -> String? {
		await SavedSecrets.password(server.passwordID, in: scope)
	}
}

/// Sheet for adding or editing a saved SSH, SFTP server. SSH signs in to a host, SFTP
/// uses the login of a saved SSH server or its own.
@MainActor
final class ServerSheet: NSObject, NSTextFieldDelegate {
	private static let kinds: [(RemoteServer.Kind, String)] = [
		(.ssh, "SSH"), (.sftp, "SFTP"),
	]

	private var server: RemoteServer
	private let project: Project
	private let isNew: Bool
	private let scope: ScopePicker
	private let oldScope: SavedScope?
	private let panel: NSPanel
	private let grid = NSGridView()
	private let kind = NSPopUpButton()
	private let name = NSTextField()
	private let host = NSTextField()
	private let port = NSTextField()
	private let user = NSTextField()
	private let authentication = NSPopUpButton()
	private let keyFile = NSTextField()
	private let password = NSSecureTextField()
	private let remotePath = NSTextField()
	private let sshServer = NSPopUpButton()
	private let keepAlive = NSTextField()
	private let localFolder = NSTextField()
	private var localRow: NSGridRow!
	private let testButton = NSButton(title: Strings.database.testConnection, target: nil, action: nil)
	private let spinner = NSProgressIndicator()
	private let status = NSTextField(wrappingLabelWithString: "")
	private let statusIcon = NSImageView()
	private var statusView: NSGridRow?
	private var testing: Task<Void, Never>?
	/// The saved SSH servers an SFTP server can use, in the order of the pop-up's items after the first.
	private var sshServers: [RemoteServer] = []
	private var sshRow: NSGridRow!
	private var hostRow: NSGridRow!
	private var userRow: NSGridRow!
	private var keepAliveRow: NSGridRow!
	private let production = NSButton(checkboxWithTitle: Strings.server.productionServer, target: nil, action: nil)
	private let saveButton: NSButton
	/// The password as loaded from the Keychain (nil while loading), an unchanged one is not written again.
	private var loadedPassword: String?
	private var authRow: NSGridRow!
	private var keyRow: NSGridRow!
	private var passwordRow: NSGridRow!

	/// Shows the sheet on `window`. `server` nil adds a new one, `scope` is where it is saved.
	static func present(on window: NSWindow, project: Project, editing server: RemoteServer? = nil,
	                    in scope: SavedScope? = nil) {
		let sheet = ServerSheet(server: server, project: project, scope: scope)
		// The completion handler keeps the sheet alive while it is shown.
		window.beginSheet(sheet.panel) { _ in _ = sheet }
	}

	private init(server: RemoteServer?, project: Project, scope: SavedScope?) {
		isNew = server == nil
		self.project = project
		self.scope = ScopePicker(project: project, current: scope)
		oldScope = scope
		self.server = server ?? RemoteServer()
		panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
		saveButton = NSButton(title: server == nil ? Strings.common.add : Strings.common.save, target: nil, action: nil)
		super.init()
		build()
		fill()
		if isNew {
			loadedPassword = ""
		} else {
			let s = self.server
			Task {
				let saved = await Servers.password(s, in: scope ?? .global) ?? ""
				loadedPassword = saved
				if password.stringValue.isEmpty { password.stringValue = saved }
			}
		}
	}

	private func build() {
		for (k, title) in Self.kinds {
			kind.addItem(withTitle: title)
			kind.lastItem?.representedObject = k.rawValue
		}
		authentication.addItems(withTitles: [Strings.server.sshKey, Strings.common.password])
		sshServers = SavedList.scopes(project).flatMap { Servers.store($0).load() }.filter { $0.kind == .ssh }
		sshServer.addItem(withTitle: Strings.server.ownLogin)
		for s in sshServers { sshServer.addItem(withTitle: s.name) }
		keepAlive.alignment = .right
		keepAlive.placeholderString = String(RemoteServer.defaultKeepAlive)
		keepAlive.delegate = self
		for popup in [kind, authentication, sshServer] {
			popup.target = self
			popup.action = #selector(changed(_:))
		}
		for field in [name, host, port, user, keyFile, password, remotePath] {
			field.delegate = self
		}
		name.placeholderString = Strings.common.required
		host.placeholderString = "example.com"
		port.alignment = .right
		keyFile.placeholderString = Strings.connection.fromSSHConfig
		password.placeholderString = Strings.connection.storedInKeychain
		remotePath.placeholderString = Strings.server.loginFolder
		localFolder.placeholderString = Strings.server.projectFolder
		localFolder.delegate = self
		production.target = self
		production.action = #selector(changed(_:))

		func label(_ text: String) -> NSTextField {
			let l = NSTextField(labelWithString: text)
			l.alignment = .right
			return l
		}
		let hostStack = NSStackView(views: [host, NSTextField(labelWithString: Strings.connection.port.label), port])
		hostStack.spacing = 6
		host.setContentHuggingPriority(.defaultLow, for: .horizontal)
		port.widthAnchor.constraint(equalToConstant: 64).isActive = true
		let keyStack = NSStackView(views: [keyFile, NSButton(title: Strings.common.choose, target: self, action: #selector(chooseKey(_:)))])
		keyStack.spacing = 6
		keyFile.setContentHuggingPriority(.defaultLow, for: .horizontal)
		let productionNote = NSTextField(wrappingLabelWithString: Strings.server.productionHint)
		productionNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		productionNote.textColor = .secondaryLabelColor

		grid.addRow(with: [label(Strings.connection.availableIn.label), scope.popup])
		grid.addRow(with: [label(Strings.connection.type.label), kind])
		grid.addRow(with: [label(Strings.common.name.label), name])
		sshRow = grid.addRow(with: [label(Strings.server.sshConnection.label), sshServer])
		hostRow = grid.addRow(with: [label(Strings.connection.host.label), hostStack])
		userRow = grid.addRow(with: [label(Strings.connection.user.label), user])
		authRow = grid.addRow(with: [label(Strings.server.logInWith.label), authentication])
		keyRow = grid.addRow(with: [label(Strings.connection.keyFile.label), keyStack])
		passwordRow = grid.addRow(with: [label(Strings.common.password.label), password])
		let keepAliveStack = NSStackView(views: [keepAlive, NSTextField(labelWithString: Strings.server.keepAliveUnit)])
		keepAliveStack.spacing = 6
		keepAlive.widthAnchor.constraint(equalToConstant: 64).isActive = true
		keepAliveRow = grid.addRow(with: [label(Strings.server.keepAlive.label), keepAliveStack])
		grid.addRow(with: [NSGridCell.emptyContentView, Self.note(Strings.server.keepAliveHint)])
		grid.addRow(with: [label(Strings.server.remoteFolderLabel.label), remotePath])
		localRow = grid.addRow(with: [label(Strings.server.localFolderLabel.label), localFolder])
		grid.addRow(with: [NSGridCell.emptyContentView, production])
		grid.addRow(with: [NSGridCell.emptyContentView, productionNote])
		grid.rowSpacing = 8
		grid.columnSpacing = 8
		grid.column(at: 0).xPlacement = .trailing
		grid.rowAlignment = .firstBaseline
		grid.column(at: 1).width = 300
		grid.column(at: 1).xPlacement = .fill

		let cancel = NSButton(title: Strings.menu.close, target: self, action: #selector(cancel(_:)))
		cancel.keyEquivalent = "\u{1b}"
		saveButton.target = self
		saveButton.action = #selector(save(_:))
		saveButton.keyEquivalent = "\r"
		testButton.target = self
		testButton.action = #selector(test(_:))
		let buttons = NSStackView(views: [cancel, saveButton])
		buttons.spacing = 12
		spinner.style = .spinning
		spinner.controlSize = .small
		spinner.isDisplayedWhenStopped = false
		status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		status.preferredMaxLayoutWidth = 270
		status.isSelectable = true
		statusIcon.isHidden = true
		let statusRow = NSStackView(views: [spinner, statusIcon, status])
		statusRow.spacing = 6
		statusRow.alignment = .centerY
		statusView = grid.addRow(with: [NSGridCell.emptyContentView, statusRow])
		statusView?.isHidden = true
		grid.addRow(with: [NSGridCell.emptyContentView, testButton])
		grid.cell(for: statusRow)?.xPlacement = .leading
		grid.cell(for: testButton)?.xPlacement = .leading

		let content = NSView()
		for v in [grid, buttons] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			content.addSubview(v)
		}
		NSLayoutConstraint.activate([
			grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
			grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
			grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
			buttons.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 20),
			buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
			buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
		])
		if !isNew { addRemoveButton(to: content, under: testButton, beside: buttons) }
		panel.contentView = content
		panel.title = isNew ? Strings.server.addServer : Strings.server.editServer
		panel.initialFirstResponder = name
	}

	private func fill() {
		let s = server
		kind.selectItem(at: Self.kinds.firstIndex { $0.0 == s.kind } ?? 0)
		name.stringValue = s.name
		host.stringValue = s.host
		port.stringValue = s.port.map(String.init) ?? ""
		user.stringValue = s.user
		authentication.selectItem(at: s.authentication == .key ? 0 : 1)
		keyFile.stringValue = s.keyFile
		remotePath.stringValue = s.remotePath
		keepAlive.stringValue = s.keepAlive.map(String.init) ?? ""
		localFolder.stringValue = s.localFolder ?? ""
		sshServer.selectItem(at: s.sshID.flatMap { id in sshServers.firstIndex { $0.id == id } }.map { $0 + 1 } ?? 0)
		production.state = s.production ? .on : .off
		update()
	}

	/// The server as entered in the fields.
	private func read() -> RemoteServer {
		var s = server
		s.kind = Self.kinds[max(kind.indexOfSelectedItem, 0)].0
		s.name = name.stringValue.trimmingCharacters(in: .whitespaces)
		s.host = host.stringValue.trimmingCharacters(in: .whitespaces)
		let portText = port.stringValue.trimmingCharacters(in: .whitespaces)
		s.port = portText.isEmpty ? nil : (Int(portText) ?? -1)
		s.user = user.stringValue.trimmingCharacters(in: .whitespaces)
		s.authentication = authentication.indexOfSelectedItem == 1 ? .password : .key
		s.keyFile = s.authentication == .key ? keyFile.stringValue : ""
		s.remotePath = remotePath.stringValue.trimmingCharacters(in: .whitespaces)
		s.production = production.state == .on
		let mapped = localFolder.stringValue.trimmingCharacters(in: .whitespaces)
		s.localFolder = mapped.isEmpty ? nil : mapped
		let alive = keepAlive.stringValue.trimmingCharacters(in: .whitespaces)
		s.keepAlive = alive.isEmpty ? nil : (Int(alive) ?? -1)
		let linked = sshServer.indexOfSelectedItem - 1
		s.sshID = s.kind == .sftp && sshServers.indices.contains(linked) ? sshServers[linked].id : nil
		if s.sshID != nil {
			// The login is the SSH server's.
			(s.host, s.port, s.user, s.keyFile, s.authentication, s.keepAlive) = ("", nil, "", "", .key, nil)
		}
		return s
	}

	private static func note(_ text: String) -> NSTextField {
		let note = NSTextField(wrappingLabelWithString: text)
		note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		note.textColor = .secondaryLabelColor
		return note
	}

	private func update() {
		let s = read()
		let linked = s.sshID != nil
		sshRow.isHidden = s.kind != .sftp
		hostRow.isHidden = linked
		userRow.isHidden = linked
		authRow.isHidden = linked
		keyRow.isHidden = s.usesPassword || linked
		passwordRow.isHidden = !s.usesPassword || linked
		keepAliveRow.isHidden = linked
		port.placeholderString = String(s.kind.defaultPort)
		user.placeholderString = Strings.connection.fromSSHConfig
		saveButton.isEnabled = s.isComplete
		testButton.isEnabled = s.isComplete && testing == nil
	}

	/// Signs in with the entered details without saving anything, and checks the remote folder.
	@objc private func test(_ sender: Any?) {
		let s = read()
		guard s.isComplete, testing == nil else { return }
		// The saved password is used while the field is untouched and the Keychain has not answered yet.
		let typed = password.stringValue
		let pass: String? = isNew || !typed.isEmpty || loadedPassword != nil ? typed : nil
		show(nil, busy: true)
		let project = project
		testing = Task {
			let message: (String, Bool)
			do {
				let link = try await ServerConnector.open(s, password: s.sshID == nil ? pass : nil, project: project)
				defer { link.close() }
				let folder = try await ServerConnector.resolvedFolder(link, folder: s.remotePath)
				message = (Strings.server.connectedIn(folder: folder), true)
			} catch {
				message = (error.localizedDescription, false)
			}
			testing = nil
			show(message, busy: false)
			update()
		}
		update()
	}

	private func show(_ message: (text: String, ok: Bool)?, busy: Bool) {
		status.stringValue = message?.text ?? ""
		status.textColor = message?.ok == false ? .systemRed : .secondaryLabelColor
		status.isHidden = message == nil
		statusIcon.isHidden = message == nil
		if let message {
			let icon = MinorStyle.resultIcon(ok: message.ok)
			statusIcon.image = icon.image
			statusIcon.contentTintColor = icon.tint
		}
		spinner.isHidden = !busy // a stopped one would still take its place
		if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
		statusView?.isHidden = message == nil && !busy
	}

	@objc private func changed(_ sender: Any?) { update() }
	func controlTextDidChange(_ obj: Notification) { update() }

	@objc private func chooseKey(_ sender: Any?) {
		let open = NSOpenPanel()
		open.message = Strings.server.chooseKey
		open.showsHiddenFiles = true
		open.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
		open.beginSheetModal(for: panel) { [weak self] response in
			guard response == .OK, let url = open.url, let self else { return }
			MainActor.assumeIsolated {
				self.keyFile.stringValue = url.path
				self.update()
			}
		}
	}

	@objc private func cancel(_ sender: Any?) { close() }

	/// A red button under the fields, level with Close and Save.
	private func addRemoveButton(to content: NSView, under field: NSView, beside buttons: NSView) {
		let button = NSButton(title: Strings.savedList.delete.withEllipsis, target: self, action: #selector(remove(_:)))
		button.image = NSImage.symbol("trash", nil)
		button.imagePosition = .imageLeading
		button.bezelColor = .systemRed
		button.hasDestructiveAction = true
		button.translatesAutoresizingMaskIntoConstraints = false
		content.addSubview(button)
		NSLayoutConstraint.activate([
			button.leadingAnchor.constraint(equalTo: field.leadingAnchor),
			button.centerYAnchor.constraint(equalTo: buttons.centerYAnchor),
			button.trailingAnchor.constraint(lessThanOrEqualTo: buttons.leadingAnchor, constant: -12),
		])
	}

	@objc private func remove(_ sender: Any?) {
		let saved = server
		let scope = oldScope ?? .global
		SavedList.confirmRemoval(of: saved.name, explanation: Strings.savedList.deleteServerInfo, on: panel,
		                         remove: { try await Servers.delete(saved, in: scope) }, done: { [weak self] in self?.close() })
	}

	@objc private func save(_ sender: Any?) {
		let s = read()
		guard s.isComplete else { return }
		// Key login keeps no password, an empty field before the saved one loaded keeps it.
		let typed = password.stringValue
		let unchanged = typed == loadedPassword || (loadedPassword == nil && typed.isEmpty)
		let pass: String? = !s.usesPassword ? "" : (unchanged ? nil : typed)
		saveButton.isEnabled = false
		Task {
			do {
				try await Servers.save(s, password: pass, in: scope.scope, from: oldScope)
				close()
			} catch {
				saveButton.isEnabled = true
				NSAlert(error: error).beginSheetModal(for: panel, completionHandler: nil)
			}
		}
	}

	private func close() {
		testing?.cancel()
		panel.sheetParent?.endSheet(panel)
	}
}
