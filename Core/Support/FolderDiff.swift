import Foundation

/// The files that differ between two folders: found on one side only, or on both with other
/// content. Links to folders are not followed and `node_modules` is skipped.
nonisolated public struct FolderDiff: Sendable, Equatable {
	public enum Status: Sendable, Equatable { case onlyOld, onlyNew, different }

	public struct Item: Sendable, Equatable {
		public var path: String
		public var status: Status
	}

	public var items: [Item] = []
	/// The walk stopped at a limit, so there may be more.
	public var truncated = false

	public static let maxItems = 20_000
	public static let maxVisited = 200_000

	public static func compare(old: URL, new: URL) -> FolderDiff {
		var result = FolderDiff()
		var visited = 0
		func full(_ root: URL, _ rel: String) -> String { rel.isEmpty ? root.path : root.path + "/" + rel }
		func add(_ path: String, _ status: Status) {
			if result.items.count >= maxItems { result.truncated = true } else { result.items.append(Item(path: path, status: status)) }
		}
		/// Every file below a folder that exists on one side only.
		func flatten(_ root: URL, _ rel: String, _ status: Status) {
			for entry in DirectoryReader.entries(full(root, rel)).sorted(by: { $0.name < $1.name }) where !result.truncated {
				let child = rel.isEmpty ? entry.name : rel + "/" + entry.name
				if entry.isFolder {
					if entry.name != "node_modules" { flatten(root, child, status) }
				} else {
					add(child, status)
				}
			}
		}
		func walk(_ rel: String) {
			let a = Dictionary(DirectoryReader.entries(full(old, rel)).map { ($0.name, $0) }, uniquingKeysWith: { $1 })
			let b = Dictionary(DirectoryReader.entries(full(new, rel)).map { ($0.name, $0) }, uniquingKeysWith: { $1 })
			for name in Set(a.keys).union(b.keys).sorted() where !result.truncated {
				visited += 1
				if visited > maxVisited { result.truncated = true; return }
				if name == "node_modules" { continue }
				let child = rel.isEmpty ? name : rel + "/" + name
				switch (a[name], b[name]) {
				case let (x?, y?) where x.isFolder && y.isFolder: walk(child)
				case let (x?, y?) where !x.isFolder && !y.isFolder:
					if !FileManager.default.contentsEqual(atPath: full(old, child), andPath: full(new, child)) { add(child, .different) }
				case let (x?, y?):
					if x.isFolder { flatten(old, child, .onlyOld) } else { add(child, .onlyOld) }
					if y.isFolder { flatten(new, child, .onlyNew) } else { add(child, .onlyNew) }
				case let (x?, nil):
					if x.isFolder { flatten(old, child, .onlyOld) } else { add(child, .onlyOld) }
				case let (nil, y?):
					if y.isFolder { flatten(new, child, .onlyNew) } else { add(child, .onlyNew) }
				default: break
				}
			}
		}
		walk("")
		return result
	}
}
