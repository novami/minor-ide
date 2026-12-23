import Foundation

/// Folders the user took out of the search of a project or put back into it, by their paths in
/// the project.
nonisolated public struct SearchFolders: Equatable, Sendable {
	static let key = "searchFolders"

	public var excluded: Set<String> = []
	public var included: Set<String> = []

	public init(excluded: Set<String> = [], included: Set<String> = []) {
		self.excluded = excluded
		self.included = included
	}

	/// From the project's `.minoride/local.json`. Read it in trusted projects only.
	public init(project: URL) {
		let stored = (try? SettingsStoreFile.local(project).read())?[Self.key] as? [String: Any]
		excluded = Set(stored?["excluded"] as? [String] ?? [])
		included = Set(stored?["included"] as? [String] ?? [])
	}

	public func save(project: URL) throws {
		try SettingsStoreFile.local(project).write(["excluded": excluded.sorted(), "included": included.sorted()], for: Self.key)
	}

	/// Whether something below `folder` was put back into the search.
	func includesBelow(_ folder: String) -> Bool {
		!included.isEmpty && included.contains { $0.hasPrefix(folder + "/") }
	}

	/// Without the choices for `folder` and everything below it.
	func cleared(_ folder: String) -> SearchFolders {
		func stays(_ path: String) -> Bool { path != folder && !path.hasPrefix(folder + "/") }
		return SearchFolders(excluded: excluded.filter(stays), included: included.filter(stays))
	}
}

/// What of a project is searched: everything but what Git ignores, `node_modules` and the packages
/// of Composer. The user's choice for a folder comes first.
nonisolated public struct SearchScope: Sendable {
	public enum Reach: Equatable, Sendable {
		case searched
		/// In a folder put back into the search, where the rules of Git do not apply.
		case included
		/// Found by its name, but its text is not searched.
		case nameOnly
		/// Not read at all.
		case skipped

		public var isSearched: Bool { self == .searched || self == .included }
	}

	public internal(set) var folders: SearchFolders
	let ignore: GitIgnoreSet
	/// The folder of Composer when packages are installed in it.
	var library: String?

	public init(root: URL, folders: SearchFolders = SearchFolders()) {
		self.folders = folders
		ignore = GitIgnoreSet(root: root)
		library = PHPAutoload.installedFolder(in: root)
	}

	/// The reach of `path` in a folder with the reach `parent`.
	func reach(of path: String, isDirectory: Bool, in parent: Reach) -> Reach {
		if isDirectory {
			if folders.excluded.contains(path) { return .skipped }
			if folders.included.contains(path) { return isHeldBack(path) ? .included : .searched }
			if parent == .skipped || path.hasSuffix("/node_modules") || path == "node_modules" { return .skipped }
			if path == library { return .nameOnly }
		}
		guard parent == .searched || parent == .nameOnly else { return parent }
		guard parent == .nameOnly || ignore.matches(path, isDirectory: isDirectory) else { return parent }
		return isDirectory && ExclusionPolicy.skipsIgnoredFolder((path as NSString).lastPathComponent) ? .skipped : .nameOnly
	}

	/// Whether Git ignores a folder or it belongs to the packages.
	private func isHeldBack(_ folder: String) -> Bool {
		library.map { folder == $0 || folder.hasPrefix($0 + "/") } == true || ignore.isIgnored(folder, isDirectory: true)
	}

	/// The reach of `path` after all its folders.
	public func reach(of path: String, isDirectory: Bool) -> Reach {
		var reach = Reach.searched
		Self.eachFolder(of: path) { reach = self.reach(of: $0, isDirectory: true, in: reach) }
		return self.reach(of: path, isDirectory: isDirectory, in: reach)
	}

	/// Whether `path` is out of the search for another reason than the rules of Git. Reads nothing.
	public func isLeftOut(_ path: String, isDirectory: Bool) -> Bool {
		var out = false
		func enter(_ folder: String) {
			if folders.excluded.contains(folder) {
				out = true
			} else if folders.included.contains(folder) {
				out = false
			} else if folder == library || folder == "node_modules" || folder.hasSuffix("/node_modules") {
				out = true
			}
		}
		Self.eachFolder(of: path, enter)
		if isDirectory { enter(path) }
		return out
	}

	/// The choices after `folder` was put into the search or taken out of it. A choice that says the
	/// same as the rules is not kept.
	public func choosing(_ folder: String, searched: Bool) -> SearchFolders {
		var result = folders.cleared(folder)
		var plain = self
		plain.folders = result
		guard plain.reach(of: folder, isDirectory: true).isSearched != searched else { return result }
		if searched { result.included.insert(folder) } else { result.excluded.insert(folder) }
		return result
	}

	/// The folders around `path`, the outermost first.
	private static func eachFolder(of path: String, _ body: (String) -> Void) {
		for slash in path.utf8.indices where path.utf8[slash] == UInt8(ascii: "/") { body(String(path[..<slash])) }
	}
}
