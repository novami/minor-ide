import Foundation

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
/// only until unlocked by hand; the unlock ends with the project's windows, and also when the
/// saved connection changes.
@MainActor
final class DatabaseWorkspace {
	private struct Open {
		let target: DatabaseTarget
		let session: any DatabaseSession
	}

	/// Preference holding the chosen connection of each project, by folder.
	private static let selectionKey = "DatabaseSelection"

	private let project: Project
	private let defaults: UserDefaults
	private var open: [Open] = []
	private var unlocked: [DatabaseTarget] = []
	/// Called after connections were added, changed or removed.
	var onChange: [() -> Void] = []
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
		for entry in open where !saved.contains(entry.target) { entry.session.close() }
		open.removeAll { !saved.contains($0.target) }
		unlocked.removeAll { !saved.contains($0) }
		for handler in onChange { handler() }
	}

	func isWritable(_ target: DatabaseTarget) -> Bool {
		!target.connection.production || unlocked.contains(target)
	}

	/// Allows or forbids writing to a production connection; it reconnects on next use, so an
	/// open transaction is rolled back.
	func setUnlocked(_ unlock: Bool, _ target: DatabaseTarget) {
		unlocked.removeAll { $0.isSame(target) }
		if unlock { unlocked.append(target) }
		disconnect(target)
	}

	func disconnect(_ target: DatabaseTarget) {
		for entry in open where entry.target.isSame(target) { entry.session.close() }
		open.removeAll { $0.target.isSame(target) }
	}

	/// The open session of `target`, connecting first when needed.
	func session(for target: DatabaseTarget) async throws -> any DatabaseSession {
		if let entry = open.first(where: { $0.target == target }) {
			if entry.session.isOpen { return entry.session }
			disconnect(target)
		}
		let writable = isWritable(target)
		let session = try await connect(target, writable: writable)
		// Another call may have connected, or the connection changed, in the meantime.
		if let entry = open.first(where: { $0.target == target }) {
			session.close()
			return entry.session
		}
		guard targets.contains(target), isWritable(target) == writable else {
			session.close()
			throw CancellationError()
		}
		open.append(Open(target: target, session: session))
		return session
	}

	private func connect(_ target: DatabaseTarget, writable: Bool) async throws -> any DatabaseSession {
		let connection = target.connection
		// A tunnel is never skipped in favour of a direct connection.
		guard connection.ssh == nil else {
			throw DatabaseError(Strings.database.notSupportedYet)
		}
		if connection.kind == .sqlite {
			return try await SQLiteSession.open(path: (connection.file as NSString).expandingTildeInPath, writable: writable)
		}
		let password = await Databases.password(connection, in: target.scope) ?? ""
		let options = ServerOptions(host: connection.host, port: connection.effectivePort ?? 0, user: connection.user,
		                            password: password, database: connection.database, caFile: connection.caFile)
		if connection.kind == .postgresql { return try await PostgresSession.open(options, writable: writable) }
		return try await MySQLSession.open(options, writable: writable)
	}

	func schemaChanged() {
		NotificationCenter.default.post(name: .databaseSchemaDidChange, object: self)
	}

	func close() {
		for entry in open { entry.session.close() }
		open = []
		unlocked = []
		if let observer { NotificationCenter.default.removeObserver(observer) }
		observer = nil
	}
}
