import Foundation

nonisolated public struct GitCommit: Equatable, Sendable {
	public let hash: String
	public let author: String
	public let date: Date
	public let subject: String

	public var shortHash: String { String(hash.prefix(8)) }
}

/// A file as it was in a commit, under the name it had there.
nonisolated public struct GitFileVersion: Equatable, Sendable {
	public let hash: String
	public let path: String
}

/// A line of a file with the commit that last changed it. `hash` is all zeros for a line
/// that is not committed yet.
nonisolated public struct GitBlameLine: Equatable, Sendable {
	public let hash: String
	public let author: String
	/// Without the angle brackets.
	public let email: String
	public let date: Date
	public let summary: String
	public let text: String
	/// The version of the file before that commit, nil when the commit added the file.
	public var previous: GitFileVersion?

	public var isCommitted: Bool { hash.contains { $0 != "0" } }
	public var shortHash: String { String(hash.prefix(8)) }
}

/// The history of a repository or a file and who changed which line.
nonisolated extension GitTool {
	/// The newest commits first, of the whole repository or of one file (followed across renames).
	public func log(path: String? = nil, limit: Int = 300, in root: URL) -> Result<[GitCommit], GitFailure> {
		let target = path.map { ["--follow", "--", $0] } ?? []
		return checked(["--literal-pathspecs", "log", "-z", "-n", String(limit), "--format=" + Self.logFormat] + target,
		               in: root).map(Self.parseLog)
	}

	/// The commits of a local branch that the current branch does not have, newest first. A commit that was
	/// picked already (same change, another hash) is not listed. Merge commits are left out, they cannot be
	/// picked without choosing a parent.
	public func missingCommits(from branch: String, limit: Int = 300, in root: URL) -> Result<[GitCommit], GitFailure> {
		checked(["log", "-z", "-n", String(limit), "--no-merges", "--cherry-pick", "--right-only",
		         "--format=" + Self.logFormat, "HEAD...refs/heads/" + branch],
		        in: root).map(Self.parseLog)
	}

	/// Applies commits, oldest first, each as a new commit here. A conflict stops it and
	/// leaves the cherry-pick open.
	public func cherryPick(_ hashes: [String], in root: URL) -> Result<Data, GitFailure> {
		guard !hashes.isEmpty, hashes.allSatisfy({ $0.count == 40 && $0.allSatisfy(\.isHexDigit) }) else { return .failure(GitFailure(message: "")) }
		return checked(["cherry-pick"] + hashes, in: root, timeout: 600)
	}

	public func abortCherryPick(in root: URL) -> Result<Data, GitFailure> {
		checked(["cherry-pick", "--abort"], in: root)
	}

	/// Four fields per commit, all separated by NUL: no field can hold one, so a name or subject
	/// cannot shift the others (a commit that does not parse would vanish from the lists).
	static let logFormat = "%H%x00%an%x00%at%x00%s"

	static func parseLog(_ data: Data) -> [GitCommit] {
		let tokens = data.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
		return stride(from: 0, to: tokens.count - tokens.count % 4, by: 4).compactMap { i in
			guard let time = TimeInterval(tokens[i + 2]) else { return nil }
			return GitCommit(hash: tokens[i], author: tokens[i + 1], date: Date(timeIntervalSince1970: time), subject: tokens[i + 3])
		}
	}

	/// The message and changes of a commit, of one file of it when `path` is given. Programs
	/// configured in the repository do not run, and a huge change is cut short.
	public func show(_ hash: String, path: String? = nil, in root: URL) -> Result<String, GitFailure> {
		guard hash.count >= 7, hash.allSatisfy(\.isHexDigit) else { return .failure(GitFailure(message: "")) }
		let target = path.map { ["--", $0] } ?? []
		return checked(["--literal-pathspecs", "show", "--no-color", "--no-ext-diff", "--no-textconv", "--patch", "--stat",
		                "--format=%an <%ae>%n%aD%n%n%B", hash] + target, in: root).map {
			String(decoding: $0.prefix(2 << 20), as: UTF8.self)
		}
	}

	/// `show` of a file of the history, also from before it was renamed. Without a path the whole commit.
	public func showFile(_ hash: String, path: String?, in root: URL) -> Result<String, GitFailure> {
		let found = show(hash, path: path, in: root)
		// Nothing at all means that the commit does not know the file under its name of today.
		guard let path, case .success("") = found, let old = self.path(of: path, in: hash, root: root), old != path else { return found }
		return show(hash, path: old, in: root)
	}

	/// The name of a file in one of its commits, which may be from before a rename.
	public func path(of path: String, in hash: String, root: URL) -> String? {
		guard hash.count == 40, hash.allSatisfy(\.isHexDigit) else { return nil }
		// Two NUL bytes start a commit, neither a hash nor a name can hold one.
		guard let data = try? checked(["--literal-pathspecs", "log", "-z", "--follow", "--name-only", "--format=%x00%x00%H", "--", path],
		                              in: root, timeout: 60).get() else { return nil }
		let tokens = data.split(separator: 0).map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .newlines) }
		return tokens.firstIndex(of: hash).flatMap { tokens.indices.contains($0 + 1) ? tokens[$0 + 1] : nil }
	}

	/// The lines of a file, each with the commit that last changed it.
	/// Blame of the file on disk, or of its committed version when `revision` is given.
	public func blame(path: String, revision: String? = nil, in root: URL) -> Result<[GitBlameLine], GitFailure> {
		checked(["-c", "core.quotePath=false", "--literal-pathspecs", "blame", "--porcelain"] + (revision.map { [$0] } ?? []) + ["--", path],
		        in: root, timeout: 60).map(Self.parseBlame)
	}

	/// A name Git put in quotes for a quote or a backslash in it.
	private static func unquoted(_ name: Substring) -> String {
		guard name.count > 1, name.hasPrefix("\""), name.hasSuffix("\"") else { return String(name) }
		return String(name.dropFirst().dropLast()).replacing(/\\(["\\])/) { String($0.output.1) }
	}

	static func parseBlame(_ data: Data) -> [GitBlameLine] {
		struct Info { var author = "", email = "", summary = "", time: TimeInterval = 0, previous: GitFileVersion? }
		var infos: [String: Info] = [:]
		var lines: [GitBlameLine] = []
		var hash = ""
		for line in String(decoding: data, as: UTF8.self).textLines {
			if line.hasPrefix("\t") {
				let info = infos[hash] ?? Info()
				lines.append(GitBlameLine(hash: hash, author: info.author, email: info.email, date: Date(timeIntervalSince1970: info.time),
				                          summary: info.summary, text: String(line.dropFirst()), previous: info.previous))
			} else if let first = line.split(separator: " ").first, first.count == 40, first.allSatisfy(\.isHexDigit) {
				hash = String(first)
			} else if line.hasPrefix("author ") {
				infos[hash, default: Info()].author = String(line.dropFirst(7))
			} else if line.hasPrefix("author-mail ") {
				infos[hash, default: Info()].email = String(line.dropFirst(12)).trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
			} else if line.hasPrefix("author-time "), let time = TimeInterval(line.dropFirst(12)) {
				infos[hash, default: Info()].time = time
			} else if line.hasPrefix("previous "), line.dropFirst(9).prefix(41).last == " " {
				infos[hash, default: Info()].previous = GitFileVersion(hash: String(line.dropFirst(9).prefix(40)), path: unquoted(line.dropFirst(50)))
			} else if line.hasPrefix("summary ") {
				infos[hash, default: Info()].summary = String(line.dropFirst(8))
			}
		}
		return lines
	}
}
