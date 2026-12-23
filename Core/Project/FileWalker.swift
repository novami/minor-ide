import Foundation

/// Walks a project folder: every file that is searched, folders in sorted order.
nonisolated public enum FileWalker {
	/// Calls `visit` with the '/'-separated path relative to `root` of every file. Stops when
	/// `visit` returns false or the task is cancelled.
	static func walk(root: URL, scope: SearchScope, visit: (String) -> Bool) {
		func rec(_ rel: String, _ parent: SearchScope.Reach) -> Bool {
			let dir = rel.isEmpty ? root.path : root.path + "/" + rel
			for entry in DirectoryReader.entries(dir).sorted(by: { $0.name < $1.name }) {
				if Task.isCancelled { return false }
				let child = rel.isEmpty ? entry.name : rel + "/" + entry.name
				let reach = scope.reach(of: child, isDirectory: entry.isFolder, in: parent)
				guard reach.isSearched || entry.isFolder && scope.folders.includesBelow(child) else { continue }
				if entry.isFolder ? !rec(child, reach) : !visit(child) { return false }
			}
			return true
		}
		_ = rec("", .searched)
	}

	/// All files of `root` (relative paths), for tests and the catalog.
	public static func files(in root: URL) -> [String] {
		var out: [String] = []
		walk(root: root, scope: SearchScope(root: root)) { out.append($0); return true }
		return out
	}
}
