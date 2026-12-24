import AppKit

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

/// Sheet for adding or editing a saved database connection.
@MainActor
final class DatabaseSheet: SavedSheet, NSOpenSavePanelDelegate {
	private static let kinds: [(DatabaseConnection.Kind, String)] = [
		(.mysql, "MySQL / MariaDB"), (.postgresql, "PostgreSQL"), (.sqlite, "SQLite"), (.redis, "Redis / Valkey"),
	]

	private let connection: DatabaseConnection
	private let database = NSTextField()
	private let file = NSTextField()
	private let caFile = NSTextField()
	private let useSSH = NSButton(checkboxWithTitle: Strings.database.useSSHTunnel, target: nil, action: nil)
	private let useContainer = NSButton(checkboxWithTitle: Strings.database.useContainer, target: nil, action: nil)
	private let container = NSComboBox()
	private let sshHost = NSTextField()
	private let sshPort = NSTextField()
	private let sshUser = NSTextField()
	private let sshKey = NSTextField()
	private var networkRows: [NSGridRow] = []
	private var fileRows: [NSGridRow] = []
	private var sshRows: [NSGridRow] = []
	private var containerRows: [NSGridRow] = []
	private var hasListedContainers = false

	/// Shows the sheet on `window`. `connection` nil adds a new one, `scope` is where it is saved.
	static func present(on window: NSWindow, project: Project, editing connection: DatabaseConnection? = nil,
	                    in scope: SavedScope? = nil) {
		DatabaseSheet(connection: connection, project: project, scope: scope).present(on: window)
	}

	private init(connection: DatabaseConnection?, project: Project, scope: SavedScope?) {
		let saved = connection ?? DatabaseConnection()
		self.connection = saved
		super.init(project: project, in: scope, isNew: connection == nil,
		           title: connection == nil ? Strings.database.addDatabase : Strings.database.editDatabase,
		           production: Strings.database.productionDatabase)
		build()
		fill()
		loadPassword { await Databases.password(saved, in: scope ?? .global) }
	}

	private func build() {
		follow([useSSH, useContainer, container])
		follow(fields: [database, file, caFile, container, sshHost, sshPort, sshUser, sshKey])
		host.placeholderString = "localhost"
		sshKey.placeholderString = Strings.connection.fromSSHConfig
		sshPort.placeholderString = Strings.connection.fromSSHConfig
		caFile.placeholderString = Strings.database.systemAuthorities

		func choose(_ action: Selector) -> NSButton {
			NSButton(title: Strings.common.choose, target: self, action: action)
		}
		addFirstRows(kinds: Self.kinds.map(\.1))
		networkRows = [
			addHostRow(),
			addRow(Strings.connection.user, user),
			addRow(Strings.common.password, password),
			addRow(Strings.common.database, database),
			addRow(Strings.database.caFileLabel, Self.row([caFile, choose(#selector(chooseCAFile(_:)))])),
			addRow(Self.note(Strings.database.tlsHint)),
		]
		let fileButtons = NSStackView(views: [
			choose(#selector(chooseFile(_:))),
			NSButton(title: Strings.database.newFile, target: self, action: #selector(newFile(_:))),
		])
		fileButtons.spacing = 6
		fileRows = [addRow(Strings.database.fileLabel, file), addRow(fileButtons)]
		let sshRow = addRow(useSSH)
		sshRow.topPadding = 4
		sshRows = [
			addRow(Strings.database.sshHostLabel, sshHost),
			addRow(Strings.database.sshPortLabel, sshPort),
			addRow(Strings.database.sshUserLabel, sshUser),
			addRow(Strings.connection.keyFile, Self.row([sshKey, choose(#selector(chooseKey(_:)))])),
		]
		container.completes = true
		addRow(useContainer)
		containerRows = [addRow(Strings.database.containerLabel, container), addRow(Self.note(Strings.database.containerHint))]
		let containerRow = grid.row(at: grid.numberOfRows - 3)
		networkRows += [sshRow] + sshRows + [containerRow] + containerRows
		finish(productionHint: Strings.database.productionHint)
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
		useContainer.state = c.container == nil ? .off : .on
		container.stringValue = c.container ?? ""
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
		c.name = Self.trimmed(name)
		c.host = Self.trimmed(host)
		c.port = Self.number(port)
		c.user = user.stringValue
		c.database = database.stringValue
		c.file = file.stringValue
		c.caFile = c.kind.isNetwork ? Self.optional(caFile) : nil
		c.ssh = useSSH.state == .on && c.kind.isNetwork
			? .init(host: Self.trimmed(sshHost), port: Self.number(sshPort), user: sshUser.stringValue, keyFile: sshKey.stringValue)
			: nil
		c.container = useContainer.state == .on && c.kind.isNetwork ? Self.trimmed(container) : nil
		c.production = production.state == .on
		return c
	}

	override func changed(_ sender: Any?) {
		// One way to the server at a time.
		if sender as? NSButton === useSSH, useSSH.state == .on { useContainer.state = .off }
		if sender as? NSButton === useContainer, useContainer.state == .on { useSSH.state = .off }
		super.changed(sender)
	}

	/// Offers the running containers, a name can be typed too.
	private func listContainers() {
		guard !hasListedContainers else { return }
		hasListedContainers = true
		Task {
			let (login, environment) = await ToolsModel.shared.processEnvironment()
			guard let docker = login.which("docker") else { return }
			let found = await Task.detached { try? DockerTool(path: docker, environment: environment).containers().get() }.value ?? []
			container.addItems(withObjectValues: found.filter(\.isRunning).map(\.name).sorted())
		}
	}

	override func update() {
		let c = read()
		if c.container != nil { listContainers() }
		for row in networkRows { row.isHidden = !c.kind.isNetwork }
		for row in fileRows { row.isHidden = c.kind.isNetwork }
		for row in sshRows { row.isHidden = !c.kind.isNetwork || useSSH.state == .off }
		for row in containerRows { row.isHidden = !c.kind.isNetwork || useContainer.state == .off }
		port.placeholderString = c.kind.defaultPort.map(String.init)
		database.placeholderString = c.kind == .redis ? "0" : nil
		allow(c.isComplete)
	}

	/// Connects with the entered details without saving anything.
	override func test() {
		let c = read()
		guard c.isComplete else { return }
		let password = testedPassword, target = DatabaseTarget(scope: scope.scope, connection: c)
		runTest {
			if c.kind == .sqlite {
				let session = try await SQLiteSession.open(path: (c.file as NSString).expandingTildeInPath, writable: false)
				session.close()
			} else {
				try await DatabaseWorkspace.test(target, password: password)
			}
			return Strings.database.testSucceeded
		}
	}

	override func save() {
		let c = read()
		guard c.isComplete else { return }
		// A SQLite connection keeps no password.
		let password = c.kind.isNetwork ? changedPassword : "", scope = scope.scope, old = oldScope
		runSave { try await Databases.save(c, password: password, in: scope, from: old) }
	}

	override func remove() {
		let saved = connection, scope = oldScope ?? .global
		confirmRemoval(of: saved.name, explanation: Strings.savedList.deleteDatabaseInfo) {
			try await Databases.delete(saved, in: scope)
		}
	}

	// MARK: Files

	@objc private func chooseFile(_ sender: Any?) {
		choose(Strings.database.chooseSQLiteFile) { [weak self] in self?.use($0) }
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
					self.update()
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
	}

	@objc private func chooseKey(_ sender: Any?) {
		choose(Strings.database.chooseTunnelKey, inSSHFolder: true) { [weak self] in self?.sshKey.stringValue = $0.path }
	}

	@objc private func chooseCAFile(_ sender: Any?) {
		choose(Strings.database.chooseCAFile) { [weak self] in self?.caFile.stringValue = $0.path }
	}
}
