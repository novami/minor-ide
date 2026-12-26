import Foundation

nonisolated extension URL {
	/// The path that is the same whether the file is there or not: the system leaves out `/private` only for existing ones.
	var stablePath: String {
		let path = standardizedFileURL.path
		return ["/private/tmp/", "/private/var/"].contains(where: path.hasPrefix) ? String(path.dropFirst("/private".count)) : path
	}

	/// Whether there is a folder now.
	var isFolder: Bool {
		var isFolder: ObjCBool = false
		return FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && isFolder.boolValue
	}
}

/// Changes of several files made as one, as a rename, kept beside the versions of Local History within the same limit.
/// Only the user can read them. A file has two lines: what the list needs, then the whole change with its texts.
nonisolated public struct ChangeHistory: Sendable {
	public struct Edit: Codable, Sendable {
		let start: Int
		let end: Int
		let text: String
	}

	/// What to do with one file to get from the text before to the one after. For one taken back that is the way to make it again.
	public struct File: Codable, Sendable {
		/// Its path when the change was made first, which stays.
		public let origin: String
		public let path: String
		/// Its new name, when it gets one.
		public let movedTo: String?
		/// What is replaced, in bytes of the text before.
		let edits: [Edit]
		public let before: String
		public let after: String
		public let isUndone: Bool
		/// A whole folder, or a file that moves with its folder. They are only taken back together.
		var folder: Folder?

		enum Folder: String, Codable, Sendable { case itself, inside }

		/// Where the file is now.
		public var current: String { movedTo ?? path }
	}

	public struct Change: Codable, Sendable, Identifiable {
		public let id: UUID
		/// `Rename “show”`
		public let title: String
		public let date: Date
		public var files: [File]

		/// The files with what can only change together with them.
		func whole(_ files: [File]) -> [File] {
			guard files.contains(where: { $0.folder != nil }) else { return files }
			let isUndone = files.allSatisfy(\.isUndone)
			return self.files.filter { $0.isUndone == isUndone }
		}
	}

	/// A change without the texts, which take up to `maxSize`.
	public struct Summary: Codable, Sendable, Identifiable {
		struct Place: Codable, Sendable {
			let origin: String
			let path: String
			let current: String
			let isUndone: Bool
		}

		public let id: UUID
		public let title: String
		public let date: Date
		let places: [Place]

		public var isUndone: Bool { places.allSatisfy(\.isUndone) }

		init(_ change: Change) {
			(id, title, date) = (change.id, change.title, change.date)
			places = change.files.map { Place(origin: $0.origin, path: $0.path, current: $0.current, isUndone: $0.isUndone) }
		}

		/// Whether it concerns the file or something in the folder.
		func concerns(_ path: String) -> Bool {
			let inside = path + "/"
			return places.contains { place in [place.origin, place.path, place.current].contains { $0 == path || $0.hasPrefix(inside) } }
		}
	}

	/// Larger ones can be taken back only until the application quits.
	static let maxSize = 16 << 20

	private static let newline = UInt8(ascii: "\n")

	let folder: URL

	public init(_ history: LocalHistory) { folder = history.root.appendingPathComponent("Changes") }

	private func url(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".json") }

	/// Stores the change in place of the one with the same `id`.
	public func save(_ change: Change) throws {
		guard change.files.reduce(0, { $0 + $1.before.utf8.count + $1.after.utf8.count }) <= Self.maxSize else { return remove(change.id) }
		let fm = FileManager.default
		try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
		// Never readable by others, not even while it is written.
		let encoder = JSONEncoder(), data = try encoder.encode(Summary(change)) + [Self.newline] + encoder.encode(change), part = folder.appendingPathComponent(UUID().uuidString + ".part")
		guard fm.createFile(atPath: part.path, contents: data, attributes: [.posixPermissions: 0o600]), rename(part.path, url(change.id).path) == 0 else {
			try? fm.removeItem(at: part)
			throw CocoaError(.fileWriteUnknown)
		}
	}

	public func remove(_ id: UUID) { try? FileManager.default.removeItem(at: url(id)) }

	public func change(_ id: UUID) -> Change? {
		guard let data = BoundedRead.data(url(id), limit: 8 * Self.maxSize), let end = data.firstIndex(of: Self.newline) else { return nil }
		return try? JSONDecoder().decode(Change.self, from: data[(end + 1)...])
	}

	/// Those that concern the file or folder, newest first.
	public func changes(of place: URL) -> [Summary] {
		let path = place.stablePath, decoder = JSONDecoder()
		let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
		return urls.filter { $0.pathExtension == "json" }.compactMap { url in
			// Mapped, so only the first line is read from the disk.
			guard let data = try? Data(contentsOf: url, options: .alwaysMapped), let end = data.firstIndex(of: Self.newline) else { return nil }
			return try? decoder.decode(Summary.self, from: data[..<end])
		}.filter { $0.concerns(path) }.sorted { $0.date > $1.date }
	}
}
