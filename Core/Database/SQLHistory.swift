import Foundation

/// The statements run in a project, newest first. Kept in the application's own folder, not
/// in the project, because statements hold data.
nonisolated public struct SQLHistory: Sendable {
	public struct Entry: Codable, Equatable, Sendable {
		public var sql: String
		public var connection: String
		public var date: Date
	}

	public static let limit = 200
	/// A longer statement (a dump) is not kept.
	public static let maxLength = 100_000

	public let url: URL

	public init(project: URL, in folder: URL = AppData.folder) {
		// A stable name from the folder's path (FNV-1a).
		var hash: UInt64 = 0xcbf2_9ce4_8422_2325
		for byte in ProjectTrust.key(project).utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
		url = folder.appendingPathComponent("sql-history/" + String(hash, radix: 16) + ".json")
	}

	public func load() -> [Entry] {
		guard let data = try? Data(contentsOf: url) else { return [] }
		let decoder = JSONDecoder()
		decoder.dateDecodingStrategy = .iso8601
		return (try? decoder.decode([Entry].self, from: data)) ?? []
	}

	/// The statement goes first, an earlier run of the same one is dropped.
	/// A statement that may set a password (`IDENTIFIED BY`, `PASSWORD '…'`) is not kept.
	public func add(_ sql: String, connection: String, date: Date = Date()) {
		let text = sql.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !text.isEmpty, text.utf8.count <= Self.maxLength, !Self.mayHoldSecret(text) else { return }
		var entries = load().filter { !($0.sql == text && $0.connection == connection) }
		entries.insert(Entry(sql: text, connection: connection, date: date), at: 0)
		write(Array(entries.prefix(Self.limit)))
	}

	static func mayHoldSecret(_ sql: String) -> Bool {
		sql.range(of: #"\b(identified|password|passwd)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
	}

	public func clear() {
		try? FileManager.default.removeItem(at: url)
	}

	private func write(_ entries: [Entry]) {
		let encoder = JSONEncoder()
		encoder.dateEncodingStrategy = .iso8601
		guard let data = try? encoder.encode(entries) else { return }
		try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
		                                         attributes: [.posixPermissions: 0o700])
		// Private from its first byte, then it takes the place of the old one at once.
		let temporary = TemporaryFiles.url(in: url.deletingLastPathComponent())
		guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]),
		      rename(temporary.path, url.path) == 0 else {
			try? FileManager.default.removeItem(at: temporary)
			return
		}
	}
}
