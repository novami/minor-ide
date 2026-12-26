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

/// Changes of several files made as one, as a rename, kept beside the versions of Local History for the same time.
/// Only the user can read them.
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

		public var isUndone: Bool { files.allSatisfy(\.isUndone) }

		/// The files with what can only change together with them.
		func whole(_ files: [File]) -> [File] {
			guard files.contains(where: { $0.folder != nil }) else { return files }
			let isUndone = files.allSatisfy(\.isUndone)
			return self.files.filter { $0.isUndone == isUndone }
		}

		/// Whether it concerns the file or something in the folder.
		func concerns(_ path: String) -> Bool {
			files.contains { file in [file.origin, file.path, file.current].contains { $0 == path || $0.hasPrefix(path + "/") } }
		}
	}

	static let maxChanges = 50
	/// Larger ones can be taken back only until the application quits.
	static let maxSize = 16 << 20
	/// All of them together on the disk. The oldest go first.
	static let maxTotal = 200 << 20

	let folder: URL

	public init(_ history: LocalHistory) { folder = history.root.appendingPathComponent("Changes") }

	private func url(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".json") }

	/// Stores the change in place of the one with the same `id`.
	public func save(_ change: Change) throws {
		guard change.files.reduce(0, { $0 + $1.before.utf8.count + $1.after.utf8.count }) <= Self.maxSize else { return remove(change.id) }
		let fm = FileManager.default
		try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
		// Never readable by others, not even while it is written.
		let data = try JSONEncoder().encode(change), part = folder.appendingPathComponent(UUID().uuidString + ".part")
		guard fm.createFile(atPath: part.path, contents: data, attributes: [.posixPermissions: 0o600]), rename(part.path, url(change.id).path) == 0 else {
			try? fm.removeItem(at: part)
			throw CocoaError(.fileWriteUnknown)
		}
	}

	public func remove(_ id: UUID) { try? FileManager.default.removeItem(at: url(id)) }

	public func change(_ id: UUID) -> Change? { read(url(id)) }

	/// Those that concern the file or folder, newest first.
	public func changes(of place: URL) -> [Change] {
		let path = place.stablePath
		// Reading a large change takes much longer than telling that the path is not in it.
		let encoder = JSONEncoder()
		let written = [JSONEncoder.OutputFormatting(), .withoutEscapingSlashes].compactMap { format in
			encoder.outputFormatting = format
			return (try? encoder.encode(path)).map { [UInt8]($0.dropLast()) }
		}
		return files().compactMap { url in
			guard let data = data(of: url), written.contains(where: { PHPUsages.contains([UInt8](data), $0) }) else { return nil }
			return try? JSONDecoder().decode(Change.self, from: data)
		}.filter { $0.concerns(path) }.sorted { $0.date > $1.date }
	}

	private func files() -> [URL] {
		((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "json" }
	}

	private func read(_ url: URL) -> Change? {
		data(of: url).flatMap { try? JSONDecoder().decode(Change.self, from: $0) }
	}

	private func data(of url: URL) -> Data? { BoundedRead.data(url, limit: 8 * Self.maxSize) }

	/// Removes what is older than the versions of Local History, or more than is kept.
	public func prune(now: Date = Date()) {
		let limit = now.addingTimeInterval(-Double(LocalHistory.keepDays) * 86_400)
		var dated: [(url: URL, date: Date)] = []
		for url in files() {
			guard let change = read(url) else {
				try? FileManager.default.removeItem(at: url)
				continue
			}
			dated.append((url, change.date))
		}
		// Left by a launch that ended while it was writing.
		for part in ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []) where part.pathExtension == "part" {
			let date = (try? part.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
			if let date, date < now.addingTimeInterval(-3600) { try? FileManager.default.removeItem(at: part) }
		}
		var total = 0
		for (at, item) in dated.sorted(by: { $0.date > $1.date }).enumerated() {
			total += (try? item.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
			if at >= Self.maxChanges || item.date < limit || total > Self.maxTotal { try? FileManager.default.removeItem(at: item.url) }
		}
	}
}
