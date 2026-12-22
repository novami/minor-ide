import AppKit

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
final class ServerSheet: SavedSheet {
	private static let kinds: [(RemoteServer.Kind, String)] = [
		(.ssh, "SSH"), (.sftp, "SFTP"),
	]

	private let server: RemoteServer
	private let project: Project
	private let authentication = NSPopUpButton()
	private let keyFile = NSTextField()
	private let remotePath = NSTextField()
	private let sshServer = NSPopUpButton()
	private let keepAlive = NSTextField()
	private let localFolder = NSTextField()
	/// The saved SSH servers an SFTP server can use, in the order of the pop-up's items after the first.
	private var sshServers: [RemoteServer] = []
	private var sshRow: NSGridRow!
	/// The rows of a login of its own.
	private var loginRows: [NSGridRow] = []
	private var keyRow: NSGridRow!
	private var passwordRow: NSGridRow!

	/// Shows the sheet on `window`. `server` nil adds a new one, `scope` is where it is saved.
	static func present(on window: NSWindow, project: Project, editing server: RemoteServer? = nil,
	                    in scope: SavedScope? = nil) {
		ServerSheet(server: server, project: project, scope: scope).present(on: window)
	}

	private init(server: RemoteServer?, project: Project, scope: SavedScope?) {
		let saved = server ?? RemoteServer()
		self.server = saved
		self.project = project
		super.init(project: project, in: scope, isNew: server == nil,
		           title: server == nil ? Strings.server.addServer : Strings.server.editServer,
		           production: Strings.server.productionServer)
		build()
		fill()
		loadPassword { await Servers.password(saved, in: scope ?? .global) }
	}

	private func build() {
		authentication.addItems(withTitles: [Strings.server.sshKey, Strings.common.password])
		sshServers = SavedList.scopes(project).flatMap { Servers.store($0).load() }.filter { $0.kind == .ssh }
		sshServer.addItem(withTitle: Strings.server.ownLogin)
		for s in sshServers { sshServer.addItem(withTitle: s.name) }
		follow([authentication, sshServer])
		follow(fields: [keyFile, remotePath, keepAlive, localFolder])
		host.placeholderString = "example.com"
		user.placeholderString = Strings.connection.fromSSHConfig
		keyFile.placeholderString = Strings.connection.fromSSHConfig
		remotePath.placeholderString = Strings.server.loginFolder
		localFolder.placeholderString = Strings.server.projectFolder
		keepAlive.alignment = .right
		keepAlive.placeholderString = String(RemoteServer.defaultKeepAlive)
		keepAlive.widthAnchor.constraint(equalToConstant: 64).isActive = true
		let keepAliveStack = NSStackView(views: [keepAlive, NSTextField(labelWithString: Strings.server.keepAliveUnit)])
		keepAliveStack.spacing = 6

		addFirstRows(kinds: Self.kinds.map(\.1))
		sshRow = addRow(Strings.server.sshConnection, sshServer)
		loginRows = [addHostRow(), addRow(Strings.connection.user, user), addRow(Strings.server.logInWith, authentication)]
		keyRow = addRow(Strings.connection.keyFile, Self.row([
			keyFile, NSButton(title: Strings.common.choose, target: self, action: #selector(chooseKey(_:))),
		]))
		passwordRow = addRow(Strings.common.password, password)
		loginRows.append(addRow(Strings.server.keepAlive, keepAliveStack))
		addRow(Self.note(Strings.server.keepAliveHint))
		addRow(Strings.server.remoteFolderLabel, remotePath)
		addRow(Strings.server.localFolderLabel, localFolder)
		finish(productionHint: Strings.server.productionHint)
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
		s.name = Self.trimmed(name)
		s.host = Self.trimmed(host)
		s.port = Self.number(port)
		s.user = Self.trimmed(user)
		s.authentication = authentication.indexOfSelectedItem == 1 ? .password : .key
		s.keyFile = s.authentication == .key ? keyFile.stringValue : ""
		s.remotePath = Self.trimmed(remotePath)
		s.production = production.state == .on
		s.localFolder = Self.optional(localFolder)
		s.keepAlive = Self.number(keepAlive)
		let linked = sshServer.indexOfSelectedItem - 1
		s.sshID = s.kind == .sftp && sshServers.indices.contains(linked) ? sshServers[linked].id : nil
		if s.sshID != nil {
			// The login is the SSH server's.
			(s.host, s.port, s.user, s.keyFile, s.authentication, s.keepAlive) = ("", nil, "", "", .key, nil)
		}
		return s
	}

	override func update() {
		let s = read()
		let linked = s.sshID != nil
		sshRow.isHidden = s.kind != .sftp
		for row in loginRows { row.isHidden = linked }
		keyRow.isHidden = s.usesPassword || linked
		passwordRow.isHidden = !s.usesPassword || linked
		port.placeholderString = String(s.kind.defaultPort)
		allow(s.isComplete)
	}

	/// Signs in with the entered details without saving anything, and checks the remote folder.
	override func test() {
		let s = read()
		guard s.isComplete else { return }
		let password = s.sshID == nil ? testedPassword : nil, project = project
		runTest {
			let link = try await ServerConnector.open(s, password: password, project: project)
			defer { link.close() }
			return Strings.server.connectedIn(folder: try await ServerConnector.resolvedFolder(link, folder: s.remotePath))
		}
	}

	override func save() {
		let s = read()
		guard s.isComplete else { return }
		// Key login keeps no password.
		let password = s.usesPassword ? changedPassword : "", scope = scope.scope, old = oldScope
		runSave { try await Servers.save(s, password: password, in: scope, from: old) }
	}

	override func remove() {
		let saved = server, scope = oldScope ?? .global
		confirmRemoval(of: saved.name, explanation: Strings.savedList.deleteServerInfo) {
			try await Servers.delete(saved, in: scope)
		}
	}

	@objc private func chooseKey(_ sender: Any?) {
		choose(Strings.server.chooseKey, inSSHFolder: true) { [weak self] in self?.keyFile.stringValue = $0.path }
	}
}
