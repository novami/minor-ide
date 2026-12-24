import AppKit

/// A saved connection as the project's panels refer to it.
struct DatabaseTarget: Equatable {
	let scope: SavedScope
	let connection: DatabaseConnection

	var id: UUID { connection.id }

	func isSame(_ other: DatabaseTarget) -> Bool { scope == other.scope && id == other.id }
}

extension Notification.Name {
	/// Posted by a `DatabaseWorkspace` after statements may have changed a schema.
	static let databaseSchemaDidChange = Notification.Name("MinorIDE.databaseSchemaDidChange")
}

/// The open database connections of a project window group. A production connection is read
/// only until unlocked by hand. The unlock ends with the project's windows, and also when the
/// saved connection changes.
@MainActor
final class DatabaseWorkspace {
	private struct Open {
		let target: DatabaseTarget
		let session: any DatabaseSession
		let tunnel: (any DatabaseTunnel)?

		var isOpen: Bool { session.isOpen && tunnel?.isRunning != false }

		func close() {
			session.close()
			tunnel?.close()
		}
	}

	/// A connection being made. Everyone asking for it meanwhile waits for the same one.
	@MainActor
	private final class Pending {
		let target: DatabaseTarget
		var task: Task<any DatabaseSession, Error>?
		var waiting = 0

		init(target: DatabaseTarget) { self.target = target }
	}

	/// Preference holding the chosen connection of each project, by folder.
	private static let selectionKey = "DatabaseSelection"

	private let project: Project
	private let defaults: UserDefaults
	private var open: [Open] = []
	private var pending: [Pending] = []
	private var unlocked: [DatabaseTarget] = []
	/// Called after connections were added, changed or removed.
	var onChange: [() -> Void] = []
	/// Called after a connection was opened or closed.
	var onOpen: [() -> Void] = []
	private var observer: NSObjectProtocol?

	init(project: Project, defaults: UserDefaults = .standard) {
		self.project = project
		self.defaults = defaults
		observer = NotificationCenter.default.addObserver(forName: .databasesDidChange, object: nil, queue: .main) { [weak self] _ in
			MainActor.assumeIsolated { self?.reload() }
		}
		project.onTrustChange.append { [weak self] in self?.reload() }
	}

	/// The saved connections: the project's own (trusted projects only), then those for all projects.
	var targets: [DatabaseTarget] {
		SavedList.scopes(project).flatMap { scope in
			Databases.store(scope).load().map { DatabaseTarget(scope: scope, connection: $0) }
		}
	}

	/// The connection last chosen in this project, while it is saved and listed.
	var remembered: DatabaseTarget? {
		get {
			guard let key = defaults.dictionary(forKey: Self.selectionKey)?[ProjectTrust.key(project.url)] as? String else { return nil }
			return targets.first { Self.key($0) == key }
		}
		set {
			var all = defaults.dictionary(forKey: Self.selectionKey) ?? [:]
			all[ProjectTrust.key(project.url)] = newValue.map(Self.key)
			defaults.set(all, forKey: Self.selectionKey)
		}
	}

	private static func key(_ target: DatabaseTarget) -> String {
		(target.scope == .global ? "global:" : "project:") + target.id.uuidString
	}

	/// Closes what no longer matches a saved connection.
	private func reload() {
		let saved = targets
		for entry in open where !saved.contains(entry.target) { entry.close() }
		open.removeAll { !saved.contains($0.target) }
		abandon { !saved.contains($0) }
		unlocked.removeAll { !saved.contains($0) }
		for handler in onChange { handler() }
	}

	func isWritable(_ target: DatabaseTarget) -> Bool {
		!target.connection.production || unlocked.contains(target)
	}

	/// Allows or forbids writing to a production connection. It reconnects on next use, so an
	/// open transaction is rolled back.
	func setUnlocked(_ unlock: Bool, _ target: DatabaseTarget) {
		unlocked.removeAll { $0.isSame(target) }
		if unlock { unlocked.append(target) }
		disconnect(target)
	}

	func disconnect(_ target: DatabaseTarget) {
		for entry in open where entry.target.isSame(target) { entry.close() }
		open.removeAll { $0.target.isSame(target) }
		abandon { $0.isSame(target) }
		// Panels showing whether the connection is open follow.
		for handler in onChange + onOpen { handler() }
	}

	private func abandon(where matches: (DatabaseTarget) -> Bool) {
		for entry in pending where matches(entry.target) { entry.task?.cancel() }
		pending.removeAll { matches($0.target) }
	}

	/// The statements run in this project.
	var history: SQLHistory { SQLHistory(project: project.url) }

	/// Not kept for a production connection, whose data the statements may name.
	func record(_ sql: String, on target: DatabaseTarget) {
		guard !target.connection.production, target.connection.kind != .redis || !RedisCommand.mayHoldSecret(sql) else { return }
		history.add(sql, connection: target.connection.name)
	}

	var hasOpenSession: Bool { open.contains(where: \.isOpen) }

	/// The session of `target` when it is open already, never connecting.
	func openSession(for target: DatabaseTarget) -> (any DatabaseSession)? {
		open.first { $0.target == target && $0.isOpen }?.session
	}

	/// The open session of `target`, connecting first when needed.
	func session(for target: DatabaseTarget) async throws -> any DatabaseSession {
		if let entry = open.first(where: { $0.target == target }) {
			if entry.isOpen { return entry.session }
			disconnect(target)
		}
		let connecting = pending.first { $0.target == target } ?? start(target)
		connecting.waiting += 1
		guard let task = connecting.task else { throw CancellationError() }
		return try await withTaskCancellationHandler {
			try await task.value
		} onCancel: {
			// Stops connecting once nobody waits for it.
			Task { @MainActor in
				connecting.waiting -= 1
				guard connecting.waiting == 0 else { return }
				task.cancel()
				self.pending.removeAll { $0 === connecting }
			}
		}
	}

	private func start(_ target: DatabaseTarget) -> Pending {
		let entry = Pending(target: target)
		pending.append(entry)
		entry.task = Task {
			defer { pending.removeAll { $0 === entry } }
			let writable = isWritable(target)
			let opened = try await Self.connect(target, writable: writable)
			// The connection may have changed in the meantime.
			guard !Task.isCancelled, targets.contains(target), isWritable(target) == writable else {
				opened.close()
				throw CancellationError()
			}
			open.append(opened)
			for handler in onOpen { handler() }
			return opened.session
		}
		return entry
	}

	/// Connects and closes again, to check the entered details. `password` nil takes the saved one.
	/// Nothing is remembered, the connection may not be saved yet.
	static func test(_ target: DatabaseTarget, password: String?) async throws {
		try await connect(target, writable: false, password: password, remember: false).close()
	}

	private static func connect(_ target: DatabaseTarget, writable: Bool, password: String? = nil,
	                            remember: Bool = true) async throws -> Open {
		let connection = target.connection
		if connection.kind == .sqlite {
			let path = (connection.file as NSString).expandingTildeInPath
			return Open(target: target, session: try await SQLiteSession.open(path: path, writable: writable), tunnel: nil)
		}
		let password = if let password { password } else { await Databases.password(connection, in: target.scope) ?? "" }
		var options = ServerOptions(host: connection.host, port: connection.effectivePort ?? 0, user: connection.user,
		                            password: password, database: connection.database, caFile: connection.caFile)
		// A tunnel is never skipped in favour of a direct connection.
		var tunnel: (any DatabaseTunnel)?
		if let ssh = connection.ssh {
			tunnel = try await openTunnel(ssh, for: target, to: options, remember: remember)
		} else if let container = connection.container {
			let (login, environment) = await ToolsModel.shared.processEnvironment()
			guard let docker = login.which("docker") else { throw DatabaseError(Strings.docker.notInstalled) }
			tunnel = try ContainerForward(container: container, host: options.host, port: options.port, docker: docker, environment: environment)
		}
		options.socket = tunnel?.socketPath
		do {
			let session: any DatabaseSession = switch connection.kind {
			case .postgresql: try await PostgresSession.open(options, writable: writable)
			case .redis: try await RedisSession.open(options, writable: writable)
			case .mysql, .sqlite: try await MySQLSession.open(options, writable: writable)
			}
			return Open(target: target, session: session, tunnel: tunnel)
		} catch {
			// The error output of ssh or docker may arrive after the connection has closed.
			if tunnel != nil { try? await Task.sleep(for: .milliseconds(100)) }
			defer { tunnel?.close() }
			if let failure = tunnel?.failure, !(error is CancellationError) { throw DatabaseError(failure) }
			throw error
		}
	}

	private static func openTunnel(_ ssh: DatabaseConnection.SSHTunnel, for target: DatabaseTarget,
	                               to server: ServerOptions, remember: Bool) async throws -> SSHForward {
		let (_, environment) = await ToolsModel.shared.processEnvironment()
		let saved = await Databases.tunnelSecrets(target.connection, in: target.scope)
		let name = target.connection.name
		let tunnel = try await SSHForward.open(ssh, host: server.host, port: server.port, environment: environment,
		                                       secrets: saved) { prompt in
			await SSHPromptAlert.ask(prompt, connection: name)
		}
		if remember, tunnel.secrets != saved {
			// The tunnel works even when the Keychain refuses. The next one asks again.
			try? await Databases.storeTunnelSecrets(tunnel.secrets, target.connection, in: target.scope)
		}
		return tunnel
	}

	func schemaChanged() {
		NotificationCenter.default.post(name: .databaseSchemaDidChange, object: self)
	}

	func close() {
		for entry in open { entry.close() }
		open = []
		abandon { _ in true }
		unlocked = []
		if let observer { NotificationCenter.default.removeObserver(observer) }
		observer = nil
	}
}
