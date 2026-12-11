import Foundation

/// The checked-out branch read straight from `HEAD` (no Git process).
nonisolated public enum GitHead: Equatable, Sendable {
	case branch(String)
	/// Detached HEAD: the commit hash.
	case detached(String)

	/// Branch name, or the first 7 characters of the hash.
	public var label: String {
		switch self {
		case .branch(let name): name
		case .detached(let hash): String(hash.prefix(7))
		}
	}

	/// Parses the contents of a `HEAD` file.
	public static func parse(_ contents: String) -> GitHead? {
		let line = contents.trimmingCharacters(in: .whitespacesAndNewlines)
		if line.hasPrefix("ref:") {
			let ref = line.dropFirst(4).trimmingCharacters(in: .whitespaces)
			let name = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst(11)) : ref
			return name.isEmpty ? nil : .branch(name)
		}
		let isHash = line.count >= 40 && line.allSatisfy(\.isHexDigit)
		return isHash ? .detached(line) : nil
	}

	/// The Git directory for `folder`: the nearest `.git` in it or above it (not above `limit`
	/// when given, so a repository around the project, which was never trusted, is not used). A `.git` file
	/// (worktree, submodule) points elsewhere with `gitdir: <path>`.
	public static func gitDirectory(for folder: URL, within limit: URL? = nil) -> URL? {
		let fm = FileManager.default
		var dir = folder.standardizedFileURL
		while true {
			let git = dir.appendingPathComponent(".git")
			var isDir: ObjCBool = false
			if fm.fileExists(atPath: git.path, isDirectory: &isDir) {
				if isDir.boolValue { return git }
				guard let text = BoundedRead.text(git, limit: 1 << 16),
				      let line = text.split(separator: "\n").first, line.hasPrefix("gitdir:") else { return nil }
				let path = line.dropFirst(7).trimmingCharacters(in: .whitespaces)
				return URL(fileURLWithPath: path, relativeTo: dir).standardizedFileURL
			}
			if let limit, dir.path == limit.standardizedFileURL.path { return nil }
			// At the root a URL's parent can be "/.." instead of "/" itself.
			let parent = dir.deletingLastPathComponent().standardizedFileURL
			if dir.path == "/" || parent.path == dir.path { return nil }
			dir = parent
		}
	}

	/// The HEAD of the repository containing `folder`, nil outside a repository.
	public static func read(for folder: URL, within limit: URL? = nil) -> GitHead? {
		guard let dir = gitDirectory(for: folder, within: limit),
		      let text = BoundedRead.text(dir.appendingPathComponent("HEAD"), limit: 1 << 16) else { return nil }
		return parse(text)
	}
}
