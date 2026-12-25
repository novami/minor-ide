import Foundation

/// An item the user saves (a database connection, a server), for all projects or for one.
nonisolated public protocol SavedItem: Codable, Sendable, Identifiable where ID == UUID {
	var name: String { get }
}

/// Saved items under one key of a JSON file, never with passwords: `{"<key>": [ … ]}`. Other
/// keys of the file are kept (the project's `local.json` holds more), and so are the order and
/// items that cannot be read, which a newer version may have written. The file is read on every
/// query, so all windows agree.
nonisolated public struct SavedItemStore<Item: SavedItem>: Sendable {
	public let storeURL: URL
	public let key: String

	public init(storeURL: URL, key: String) {
		self.storeURL = storeURL
		self.key = key
	}

	/// `~/Library/Application Support/MinorIDE/<file>`, for all projects.
	public static func defaultURL(_ file: String) -> URL {
		AppData.folder.appendingPathComponent(file)
	}

	/// The project's personal settings `.minoride/local.json` (not read in Restricted Mode).
	public static func projectURL(_ project: URL) -> URL {
		SettingsStoreFile.local(project).url
	}

	/// Items sorted by name, an unreadable file has none.
	public func load() -> [Item] {
		let items = ((try? stored()) ?? []).compactMap(Self.item)
		return items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
	}

	/// Whether the file is there but holds something else, as after a merge with conflicts.
	public var isUnreadable: Bool { (try? file.read()) == nil }

	/// Adds the item or replaces the one with the same id.
	public func save(_ item: Item) throws {
		var all = try stored()
		let new = try JSONSerialization.jsonObject(with: JSONEncoder().encode(item))
		if let i = all.firstIndex(where: { Self.item($0)?.id == item.id }) {
			all[i] = new
		} else {
			all.append(new)
		}
		try file.write(all, for: key)
	}

	public func remove(id: UUID) throws {
		guard let all = try? stored(), all.contains(where: { Self.item($0)?.id == id }) else { return }
		try file.write(all.filter { Self.item($0)?.id != id }, for: key)
	}

	private var file: SettingsStoreFile { SettingsStoreFile(url: storeURL) }

	private func stored() throws -> [Any] { try file.read()[key] as? [Any] ?? [] }

	private static func item(_ stored: Any) -> Item? {
		guard JSONSerialization.isValidJSONObject(stored), let data = try? JSONSerialization.data(withJSONObject: stored) else { return nil }
		return try? JSONDecoder().decode(Item.self, from: data)
	}
}

/// A JSON object in a file the app writes key by key. The other keys are kept.
nonisolated struct SettingsStoreFile {
	let url: URL

	/// The project's personal settings `.minoride/local.json`.
	static func local(_ project: URL) -> SettingsStoreFile {
		SettingsStoreFile(url: project.appendingPathComponent(".minoride/local.json"))
	}

	/// A missing file is empty, an unreadable one throws, so saving never overwrites it.
	func read() throws -> [String: Any] {
		guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
		guard let data = BoundedRead.data(url), let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
			throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
		}
		return object
	}

	func write(_ value: Any, for key: String) throws {
		let folder = url.deletingLastPathComponent()
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		if url.lastPathComponent == "local.json" && folder.lastPathComponent == ".minoride" {
			try ignoreLocalSettings(in: folder)
		}
		var object = try read()
		object[key] = value
		let data = try JSONSerialization.data(withJSONObject: object,
		                                      options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
		try (data + Data("\n".utf8)).write(to: url, options: .atomic)
	}

	/// Personal settings stay out of the repository: `.minoride/.gitignore` lists `local.json`.
	private func ignoreLocalSettings(in folder: URL) throws {
		let ignore = folder.appendingPathComponent(".gitignore")
		let current: String
		if let text = BoundedRead.text(ignore) {
			current = text
		} else {
			// One that cannot be read is left alone, writing would replace what it holds.
			guard !FileManager.default.fileExists(atPath: ignore.path) else { return }
			current = ""
		}
		let lines = current.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
		guard !lines.contains("local.json"), !lines.contains("/local.json") else { return }
		let text = current.isEmpty || current.hasSuffix("\n") ? current : current + "\n"
		try (text + "local.json\n").write(to: ignore, atomically: true, encoding: .utf8)
	}
}
