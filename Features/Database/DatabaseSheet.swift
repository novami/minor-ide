import AppKit
import MinorUI

extension Notification.Name {
	/// Posted on the main thread after a saved database was added, changed or deleted.
	static let databasesDidChange = Notification.Name("MinorIDE.databasesDidChange")
}

/// Saving and deleting connections: the settings file without passwords, the password in the
/// Keychain (see `SavedSecrets`).
enum Databases {
	static let global = ConnectionStore()

	static func store(_ scope: SavedScope) -> ConnectionStore {
		switch scope {
		case .global: global
		case .project(let url): ConnectionStore(project: url)
		}
	}

	/// Saves into `scope`. `old` is where the connection was, it moves out of there.
	static func save(_ connection: DatabaseConnection, password: String?, in scope: SavedScope,
	                 from old: SavedScope?) async throws {
		try await SavedSecrets.store(password, connection.passwordID, in: scope, from: old)
		try await SavedSecrets.store(nil, connection.tunnelSecretsID, in: scope, from: old)
		try store(scope).save(connection)
		if let old, old != scope {
			try store(old).remove(id: connection.id)
			try await SavedSecrets.remove(connection.passwordID, in: old)
			try await SavedSecrets.remove(connection.tunnelSecretsID, in: old)
		}
		NotificationCenter.default.post(name: .databasesDidChange, object: nil)
	}

	static func delete(_ connection: DatabaseConnection, in scope: SavedScope) async throws {
		try store(scope).remove(id: connection.id)
		NotificationCenter.default.post(name: .databasesDidChange, object: nil)
		try await SavedSecrets.remove(connection.passwordID, in: scope)
		try await SavedSecrets.remove(connection.tunnelSecretsID, in: scope)
	}

	/// Remembered passwords and passphrases of the SSH tunnel, by question of `ssh`.
	static func tunnelSecrets(_ connection: DatabaseConnection, in scope: SavedScope) async -> [String: String] {
		guard let text = await SavedSecrets.password(connection.tunnelSecretsID, in: scope) else { return [:] }
		return (try? JSONDecoder().decode([String: String].self, from: Data(text.utf8))) ?? [:]
	}

	static func storeTunnelSecrets(_ secrets: [String: String], _ connection: DatabaseConnection,
	                               in scope: SavedScope) async throws {
		if secrets.isEmpty {
			try await SavedSecrets.remove(connection.tunnelSecretsID, in: scope)
		} else {
			let text = String(decoding: try JSONEncoder().encode(secrets), as: UTF8.self)
			try await SavedSecrets.store(text, connection.tunnelSecretsID, in: scope, from: nil)
		}
	}

	static func password(_ connection: DatabaseConnection, in scope: SavedScope) async -> String? {
		await SavedSecrets.password(connection.passwordID, in: scope)
	}
}

/// Sheet for adding or editing a saved database connection. Testing and connecting come in phase 6.
@MainActor
final class DatabaseSheet: NSObject, NSTextFieldDelegate, NSOpenSavePanelDelegate {
	private static let kinds: [(DatabaseConnection.Kind, String)] = [
		(.mysql, "MySQL / MariaDB"), (.postgresql, "PostgreSQL"), (.sqlite, "SQLite"),
	]

	private var connection: DatabaseConnection
	private let isNew: Bool
	private let scope: ScopePicker
	private let oldScope: SavedScope?
	private let panel: NSPanel
	private let grid: NSGridView
	private let kind = NSPopUpButton()
	private let name = NSTextField()
	private let host = NSTextField()
	private let port = NSTextField()
	private let user = NSTextField()
	private let password = NSSecureTextField()
	private let database = NSTextField()
	private let file = NSTextField()
	private let caFile = NSTextField()
	private let useSSH = NSButton(checkboxWithTitle: Strings.database.useSSHTunnel, target: nil, action: nil)
	private let sshHost = NSTextField()
	private let sshPort = NSTextField()
	private let sshUser = NSTextField()
	private let sshKey = NSTextField()
	private let production = NSButton(checkboxWithTitle: Strings.database.productionDatabase, target: nil, action: nil)
	private let saveButton: NSButton
	private let testButton = NSButton(title: Strings.database.testConnection, target: nil, action: nil)
	private let spinner = NSProgressIndicator()
	private let status = NSTextField(wrappingLabelWithString: "")
	private let statusIcon = NSImageView()
	private var testing: Task<Void, Never>?
	private var statusView: NSGridRow?
	/// The password as loaded from the Keychain (nil while loading), an unchanged one is not written again.
	private var loadedPassword: String?
	private var networkRows: [NSGridRow] = []
	private var fileRows: [NSGridRow] = []
	private var sshRows: [NSGridRow] = []

	/// Shows the sheet on `window`. `connection` nil adds a new one, `scope` is where it is saved.
	static func present(on window: NSWindow, project: Project, editing connection: DatabaseConnection? = nil,
	                    in scope: SavedScope? = nil) {
		let sheet = DatabaseSheet(connection: connection, project: project, scope: scope)
		// The completion handler keeps the sheet alive while it is shown.
		window.beginSheet(sheet.panel) { _ in _ = sheet }
	}

	private init(connection: DatabaseConnection?, project: Project, scope: SavedScope?) {
		isNew = connection == nil
		self.scope = ScopePicker(project: project, current: scope)
		oldScope = scope
		self.connection = connection ?? DatabaseConnection()
		panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
		saveButton = NSButton(title: connection == nil ? Strings.common.add : Strings.common.save, target: nil, action: nil)
		grid = NSGridView()
		super.init()
		build()
		fill()
		if isNew {
			loadedPassword = ""
		} else {
			let c = self.connection
			Task {
				let saved = await Databases.password(c, in: scope ?? .global) ?? ""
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
		kind.target = self
		kind.action = #selector(changed(_:))
		for field in [name, host, port, user, password, database, file, caFile, sshHost, sshPort, sshUser, sshKey] {
			field.delegate = self
		}
		name.placeholderString = Strings.common.required
		host.placeholderString = "localhost"
		port.alignment = .right
		sshKey.placeholderString = Strings.connection.fromSSHConfig
		sshPort.placeholderString = Strings.connection.fromSSHConfig
		caFile.placeholderString = Strings.database.systemAuthorities
		password.placeholderString = Strings.connection.storedInKeychain
		useSSH.target = self
		useSSH.action = #selector(changed(_:))
		production.target = self
		production.action = #selector(changed(_:))

		func label(_ text: String) -> NSTextField {
			let l = NSTextField(labelWithString: text)
			l.alignment = .right
			return l
		}
		func choose(_ action: Selector) -> NSButton {
			NSButton(title: Strings.common.choose, target: self, action: action)
		}
		func withButton(_ field: NSTextField, _ button: NSButton) -> NSView {
			let stack = NSStackView(views: [field, button])
			stack.spacing = 6
			field.setContentHuggingPriority(.defaultLow, for: .horizontal)
			return stack
		}
		let hostRow = NSStackView(views: [host, NSTextField(labelWithString: Strings.connection.port.label), port])
		hostRow.spacing = 6
		host.setContentHuggingPriority(.defaultLow, for: .horizontal)
		port.widthAnchor.constraint(equalToConstant: 64).isActive = true
		let productionNote = NSTextField(wrappingLabelWithString: Strings.database.productionHint)
		productionNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		productionNote.textColor = .secondaryLabelColor

		grid.addRow(with: [label(Strings.connection.availableIn.label), scope.popup])
		grid.addRow(with: [label(Strings.connection.type.label), kind])
		grid.addRow(with: [label(Strings.common.name.label), name])
		networkRows = [
			grid.addRow(with: [label(Strings.connection.host.label), hostRow]),
			grid.addRow(with: [label(Strings.connection.user.label), user]),
			grid.addRow(with: [label(Strings.common.password.label), password]),
			grid.addRow(with: [label(Strings.common.database.label), database]),
		]
		let tlsNote = NSTextField(wrappingLabelWithString: Strings.database.tlsHint)
		tlsNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		tlsNote.textColor = .secondaryLabelColor
		networkRows += [
			grid.addRow(with: [label(Strings.database.caFileLabel.label), withButton(caFile, choose(#selector(chooseCAFile(_:))))]),
			grid.addRow(with: [NSGridCell.emptyContentView, tlsNote]),
		]
		let fileButtons = NSStackView(views: [
			choose(#selector(chooseFile(_:))),
			NSButton(title: Strings.database.newFile, target: self, action: #selector(newFile(_:))),
		])
		fileButtons.spacing = 6
		fileRows = [
			grid.addRow(with: [label(Strings.database.fileLabel.label), file]),
			grid.addRow(with: [NSGridCell.emptyContentView, fileButtons]),
		]
		let sshRow = grid.addRow(with: [NSGridCell.emptyContentView, useSSH])
		sshRows = [
			grid.addRow(with: [label(Strings.database.sshHostLabel.label), sshHost]),
			grid.addRow(with: [label(Strings.database.sshPortLabel.label), sshPort]),
			grid.addRow(with: [label(Strings.database.sshUserLabel.label), sshUser]),
			grid.addRow(with: [label(Strings.connection.keyFile.label), withButton(sshKey, choose(#selector(chooseKey(_:))))]),
		]
		networkRows.append(sshRow)
		networkRows += sshRows
		grid.addRow(with: [NSGridCell.emptyContentView, production])
		grid.addRow(with: [NSGridCell.emptyContentView, productionNote])
		grid.rowSpacing = 8
		grid.columnSpacing = 8
		grid.column(at: 0).xPlacement = .trailing
		grid.rowAlignment = .firstBaseline
		grid.column(at: 1).width = 300
		// The fields fill the column, a typed text must not shrink them.
		grid.column(at: 1).xPlacement = .fill
		sshRow.topPadding = 4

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
		panel.title = isNew ? Strings.database.addDatabase : Strings.database.editDatabase
		panel.initialFirstResponder = name
	}

	private func fill() {
		let c = connection
		kind.selectItem(at: Self.kinds.firstIndex { $0.0 == c.kind } ?? 0)
		name.stringValue = c.name
		host.stringValue = c.host
		port.stringValue = c.port.map(String.init) ?? ""
		user.stringValue = c.user
		database.stringValue = c.database
		file.stringValue = c.file
		caFile.stringValue = c.caFile ?? ""
		useSSH.state = c.ssh == nil ? .off : .on
		sshHost.stringValue = c.ssh?.host ?? ""
		sshPort.stringValue = c.ssh?.port.map(String.init) ?? ""
		sshUser.stringValue = c.ssh?.user ?? ""
		sshKey.stringValue = c.ssh?.keyFile ?? ""
		production.state = c.production ? .on : .off
		update()
	}

	/// The connection as entered in the fields.
	private func read() -> DatabaseConnection {
		var c = connection
		c.kind = Self.kinds[max(kind.indexOfSelectedItem, 0)].0
		c.name = name.stringValue.trimmingCharacters(in: .whitespaces)
		c.host = host.stringValue.trimmingCharacters(in: .whitespaces)
		c.port = Self.number(port)
		c.user = user.stringValue
		c.database = database.stringValue
		c.file = file.stringValue
		let authority = caFile.stringValue.trimmingCharacters(in: .whitespaces)
		c.caFile = authority.isEmpty || !c.kind.isNetwork ? nil : authority
		c.ssh = useSSH.state == .on && c.kind.isNetwork
			? .init(host: sshHost.stringValue.trimmingCharacters(in: .whitespaces), port: Self.number(sshPort),
			        user: sshUser.stringValue,
			        keyFile: sshKey.stringValue)
			: nil
		c.production = production.state == .on
		return c
	}

	/// A port field: empty is the default, anything but a number is invalid.
	private static func number(_ field: NSTextField) -> Int? {
		let text = field.stringValue.trimmingCharacters(in: .whitespaces)
		return text.isEmpty ? nil : (Int(text) ?? -1)
	}

	private func update() {
		let c = read()
		for row in networkRows { row.isHidden = !c.kind.isNetwork }
		for row in fileRows { row.isHidden = c.kind.isNetwork }
		for row in sshRows { row.isHidden = !c.kind.isNetwork || useSSH.state == .off }
		port.placeholderString = c.kind.defaultPort.map(String.init)
		saveButton.isEnabled = c.isComplete
		testButton.isEnabled = c.isComplete && testing == nil
	}

	/// Connects with the entered details without saving anything.
	@objc private func test(_ sender: Any?) {
		let c = read()
		guard c.isComplete, testing == nil else { return }
		// The saved password is used while the field is untouched and the Keychain has not answered yet.
		let typed = password.stringValue
		let pass: String? = isNew || !typed.isEmpty || loadedPassword != nil ? typed : nil
		show(nil, busy: true)
		let target = DatabaseTarget(scope: scope.scope, connection: c)
		testing = Task {
			let message: (String, Bool)
			do {
				if c.kind == .sqlite {
					let session = try await SQLiteSession.open(path: (c.file as NSString).expandingTildeInPath, writable: false)
					session.close()
				} else {
					try await DatabaseWorkspace.test(target, password: pass)
				}
				message = (Strings.database.testSucceeded, true)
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

	@objc private func chooseFile(_ sender: Any?) {
		let open = NSOpenPanel()
		open.message = Strings.database.chooseSQLiteFile
		open.beginSheetModal(for: panel) { [weak self] response in
			guard response == .OK, let url = open.url, let self else { return }
			MainActor.assumeIsolated { self.use(url) }
		}
	}

	/// Creates an empty database file and fills it in.
	@objc private func newFile(_ sender: Any?) {
		let save = NSSavePanel()
		save.message = Strings.database.newSQLiteFile
		save.nameFieldStringValue = "database.sqlite"
		save.delegate = self
		save.beginSheetModal(for: panel) { [weak self] response in
			guard response == .OK, let url = save.url, let self else { return }
			MainActor.assumeIsolated {
				do {
					try SQLiteSession.create(at: url)
					self.use(url)
				} catch {
					NSAlert(error: error).beginSheetModal(for: self.panel, completionHandler: nil)
				}
			}
		}
	}

	/// An existing database is never replaced by an empty one.
	func panel(_ sender: Any, validate url: URL) throws {
		if SQLiteSession.exists(at: url) {
			throw DatabaseError(Strings.database.fileExists(name: url.lastPathComponent))
		}
	}

	private func use(_ url: URL) {
		file.stringValue = url.path
		if name.stringValue.isEmpty { name.stringValue = url.deletingPathExtension().lastPathComponent }
		update()
	}

	@objc private func chooseKey(_ sender: Any?) {
		let open = NSOpenPanel()
		open.message = Strings.database.chooseTunnelKey
		open.showsHiddenFiles = true
		open.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
		open.beginSheetModal(for: panel) { [weak self] response in
			guard response == .OK, let url = open.url, let self else { return }
			MainActor.assumeIsolated {
				self.sshKey.stringValue = url.path
				self.update()
			}
		}
	}

	@objc private func chooseCAFile(_ sender: Any?) {
		let open = NSOpenPanel()
		open.message = Strings.database.chooseCAFile
		open.beginSheetModal(for: panel) { [weak self] response in
			guard response == .OK, let url = open.url, let self else { return }
			MainActor.assumeIsolated {
				self.caFile.stringValue = url.path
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
		let saved = connection
		let scope = oldScope ?? .global
		SavedList.confirmRemoval(of: saved.name, explanation: Strings.savedList.deleteDatabaseInfo, on: panel,
		                         remove: { try await Databases.delete(saved, in: scope) }, done: { [weak self] in self?.close() })
	}

	@objc private func save(_ sender: Any?) {
		let c = read()
		guard c.isComplete else { return }
		// A SQLite connection keeps no password, an empty field before the saved one loaded keeps it.
		let typed = password.stringValue
		let unchanged = typed == loadedPassword || (loadedPassword == nil && typed.isEmpty)
		let pass: String? = !c.kind.isNetwork ? "" : (unchanged ? nil : typed)
		saveButton.isEnabled = false
		Task {
			do {
				try await Databases.save(c, password: pass, in: scope.scope, from: oldScope)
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
