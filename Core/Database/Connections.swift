import Foundation

/// A saved database connection. Passwords are never part of it: they live in the Keychain
/// under `passwordID`.
nonisolated public struct DatabaseConnection: SavedItem, Equatable {
	public enum Kind: String, Codable, Sendable, CaseIterable {
		case mysql, postgresql, sqlite, redis

		public var defaultPort: Int? {
			switch self {
			case .mysql: 3306
			case .postgresql: 5432
			case .sqlite: nil
			case .redis: 6379
			}
		}

		public var isNetwork: Bool { self != .sqlite }
	}

	/// A tunnel over the system `ssh -L` to a Unix socket: `~/.ssh/config` and ssh-agent apply.
	public struct SSHTunnel: Codable, Sendable, Equatable {
		public var host: String
		/// nil takes it from `~/.ssh/config`, 22 by default.
		public var port: Int?
		public var user: String
		/// Private key file. Empty uses `~/.ssh/config` and the agent.
		public var keyFile: String

		public init(host: String = "", port: Int? = nil, user: String = "", keyFile: String = "") {
			self.host = host
			self.port = port
			self.user = user
			self.keyFile = keyFile
		}
	}

	public var id: UUID
	public var name: String
	public var kind: Kind
	public var host: String
	/// nil uses the kind's default port.
	public var port: Int?
	public var user: String
	public var database: String
	/// The database file of SQLite.
	public var file: String
	public var ssh: SSHTunnel?
	/// The name of a Docker container to connect in, where the host is meant as seen from it.
	public var container: String?
	public var production: Bool
	/// Certificate authorities a network server is verified against, instead of the system's.
	public var caFile: String?

	public init(id: UUID = UUID(), name: String = "", kind: Kind = .mysql, host: String = "localhost",
	            port: Int? = nil, user: String = "", database: String = "", file: String = "",
	            ssh: SSHTunnel? = nil, container: String? = nil, production: Bool = false, caFile: String? = nil) {
		self.id = id
		self.name = name
		self.kind = kind
		self.host = host
		self.port = port
		self.user = user
		self.database = database
		self.file = file
		self.ssh = ssh
		self.container = container
		self.production = production
		self.caFile = caFile
	}

	/// Keychain account of the password.
	public var passwordID: String { "database." + id.uuidString }

	/// Keychain account of what the SSH tunnel asked for.
	public var tunnelSecretsID: String { passwordID + ".ssh" }

	public var effectivePort: Int? { port ?? kind.defaultPort }

	/// Everything required for the kind is filled in.
	public var isComplete: Bool {
		guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
		if let port, !(1...65535).contains(port) { return false }
		if let ssh {
			if ssh.host.trimmingCharacters(in: .whitespaces).isEmpty { return false }
			if let port = ssh.port, !(1...65535).contains(port) { return false }
		}
		if let container, !ContainerForward.isName(container) { return false }
		// Databases of Redis have numbers.
		if kind == .redis, !database.isEmpty, database.wholeMatch(of: #/\d{1,5}/#) == nil { return false }
		return kind.isNetwork ? !host.trimmingCharacters(in: .whitespaces).isEmpty : !file.isEmpty
	}

	/// A short description for lists: `user@host:port/database` or the file name.
	public var summary: String {
		guard kind.isNetwork else { return (file as NSString).lastPathComponent }
		// The container says more than its own localhost.
		let place = container.map { host == "localhost" ? $0 : $0 + " " + host } ?? host
		var s = user.isEmpty ? place : user + "@" + place
		if let port, port != kind.defaultPort { s += ":\(port)" }
		if !database.isEmpty { s += "/" + database }
		return s
	}
}

/// Saved connections in `databases.json` for all projects, or a project's own (see `SavedItemStore`).
public typealias ConnectionStore = SavedItemStore<DatabaseConnection>

nonisolated extension SavedItemStore where Item == DatabaseConnection {
	public init(storeURL: URL = ConnectionStore.defaultURL("databases.json")) {
		self.init(storeURL: storeURL, key: "databases")
	}

	/// The project's own databases in `.minoride/local.json`.
	public init(project: URL) {
		self.init(storeURL: ConnectionStore.projectURL(project), key: "databases")
	}
}
