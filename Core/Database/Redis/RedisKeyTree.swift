/// Keys in folders by the parts of their names between colons, as `session:1` in `session`.
nonisolated public struct RedisKeyFolder: Equatable, Sendable {
	/// The part of the names, empty for the root.
	public private(set) var name: String
	/// With the parts before it, `queue:mail:`.
	public let path: String
	public internal(set) var folders: [RedisKeyFolder] = []
	public internal(set) var keys: [SchemaTable] = []
	/// With those of its folders.
	public private(set) var count = 0

	private static let maxDepth = 20

	/// A part that only one key has makes no folder.
	public static func tree(_ keys: [SchemaTable]) -> RedisKeyFolder { RedisKeyFolder(name: "", path: "", keys: keys[...], depth: 0) }

	private init(name: String, path: String, keys all: ArraySlice<SchemaTable>, depth: Int) {
		(self.name, self.path, count) = (name, path, all.count)
		var groups: [Substring: [SchemaTable]] = [:], order: [Substring] = []
		for key in all {
			let rest = key.name.dropFirst(path.count)
			guard depth < Self.maxDepth, let colon = rest.firstIndex(of: ":") else {
				self.keys.append(key)
				continue
			}
			let part = rest[..<colon]
			if groups[part] == nil { order.append(part) }
			groups[part, default: []].append(key)
		}
		for part in order {
			let members = groups[part] ?? []
			if members.count == 1 {
				self.keys += members
			} else {
				var folder = RedisKeyFolder(name: String(part), path: path + part + ":", keys: members[...], depth: depth + 1)
				// With nothing but one folder inside, both are one row.
				if folder.keys.isEmpty, folder.folders.count == 1, var only = folder.folders.first {
					only.name = folder.name + ":" + only.name
					folder = only
				}
				folders.append(folder)
			}
		}
		folders.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
		self.keys.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
	}
}
