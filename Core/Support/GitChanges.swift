import Foundation

/// One changed file of `git status`. Paths are relative to the repository root.
nonisolated public struct GitChange: Equatable, Sendable {
	public enum Kind: CaseIterable, Sendable {
		case modified, added, deleted, renamed, untracked, conflicted
	}

	/// How much of the change is in the index, so in the next commit.
	public enum Staging: Equatable, Sendable {
		case none, partial, full
	}

	public let path: String
	/// The earlier path of a renamed or copied file.
	public let original: String?
	public let kind: Kind
	public let staging: Staging
	public let isSubmodule: Bool

	/// A submodule or a nested repository is a folder: it is never thrown away from here.
	public var canDiscard: Bool { kind != .conflicted && !isSubmodule && !path.hasSuffix("/") }
}

/// The changes anywhere inside a folder.
nonisolated public struct GitFolderChanges: Equatable, Sendable {
	public private(set) var counts: [GitChange.Kind: Int] = [:]

	public init(_ kinds: GitChange.Kind...) {
		for kind in kinds { counts[kind, default: 0] += 1 }
	}

	/// The one kind of all the changes, `.modified` for a mixture. A conflict is never hidden in one.
	public var kind: GitChange.Kind {
		if counts[.conflicted] != nil { return .conflicted }
		return counts.count == 1 ? counts.keys.first ?? .modified : .modified
	}

	/// Of every folder with a change, by its path without a slash at the end. The top one is "".
	public static func folders(of files: [String: GitChange.Kind]) -> [String: GitFolderChanges] {
		var result: [String: GitFolderChanges] = [:]
		for (path, kind) in files {
			result["", default: .init()].counts[kind, default: 0] += 1
			for slash in path.utf8.indices where path.utf8[slash] == UInt8(ascii: "/") {
				result[String(path[..<slash]), default: .init()].counts[kind, default: 0] += 1
			}
		}
		return result
	}
}

nonisolated extension GitChange {
	/// Files Git does not follow yet: `path` itself or those inside the folder `path` ("" is the top one).
	/// A repository inside another one is a path with a slash at its end and is left out.
	static func untracked(at path: String, in kinds: [String: Kind]) -> [String] {
		kinds.filter { file, kind in
			kind == .untracked && !file.hasSuffix("/") && (path.isEmpty || file == path || file.hasPrefix(path + "/"))
		}.keys.sorted()
	}
}

nonisolated public struct GitRemote: Equatable, Sendable {
	public let name: String
	public let address: String
}

nonisolated public struct GitStatus: Equatable, Sendable {
	public var changes: [GitChange] = []
	/// Ignored files and folders, these without what they hold. Only when asked for.
	public var ignored: Set<String> = []
	/// Nil with a detached HEAD.
	public var branch: String?
	/// The branch pulled from and pushed to, with the commits only here and only there.
	public var upstream: String?
	public var ahead = 0
	public var behind = 0

	public init() {}

	/// Parses `git status --porcelain=v2 --branch -z`.
	public static func parse(_ data: Data) -> GitStatus {
		var status = GitStatus()
		var records = data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }.makeIterator()
		while let record = records.next() {
			if record.hasPrefix("# branch.head ") {
				let name = String(record.dropFirst(14))
				status.branch = name == "(detached)" ? nil : name
				continue
			}
			if record.hasPrefix("# branch.upstream ") {
				status.upstream = String(record.dropFirst(18))
				continue
			}
			if record.hasPrefix("# branch.ab ") {
				// "+<ahead> -<behind>"
				let counts = record.dropFirst(12).split(separator: " ").compactMap { Int($0.dropFirst()) }
				if counts.count == 2 { (status.ahead, status.behind) = (counts[0], counts[1]) }
				continue
			}
			if record.hasPrefix("! ") {
				let path = record.dropFirst(2)
				status.ignored.insert(String(path.hasSuffix("/") ? path.dropLast() : path))
				continue
			}
			// The number of space separated fields before the path.
			let fields: Int
			switch record.first {
			case "1": fields = 8
			case "2": fields = 9
			case "u": fields = 10
			case "?": fields = 1
			default: continue
			}
			let parts = splitFields(record, count: fields)
			guard parts.count == fields + 1 else { continue }
			let path = String(parts[fields])
			let original = record.first == "2" ? records.next() : nil
			if record.first == "?" {
				status.changes.append(GitChange(path: path, original: nil, kind: .untracked, staging: .none,
				                                isSubmodule: false))
				continue
			}
			let xy = Array(parts[1])
			guard xy.count == 2 else { continue }
			let kind: GitChange.Kind
			// A copy is a new file. Its source is a change of its own.
			let copied = xy.contains("C")
			if record.first == "u" {
				kind = .conflicted
			} else if xy.contains("D") {
				kind = .deleted
			} else if record.first == "2", !copied {
				kind = .renamed
			} else {
				kind = copied || xy.contains("A") ? .added : .modified
			}
			let staging: GitChange.Staging = kind == .conflicted || xy[0] == "." ? .none : xy[1] == "." ? .full : .partial
			status.changes.append(GitChange(path: path, original: copied ? nil : original, kind: kind, staging: staging,
			                                isSubmodule: parts[2].hasPrefix("S")))
		}
		status.changes.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
		return status
	}

	/// Splits at the first `count` spaces, by scalar: a Character split would not break at a
	/// space followed by a combining mark, and the path would come out as the tail of a file name.
	private static func splitFields(_ record: String, count: Int) -> [String] {
		var parts: [String] = []
		var current = String.UnicodeScalarView()
		for scalar in record.unicodeScalars {
			if parts.count < count, scalar == " " {
				parts.append(String(current))
				current = String.UnicodeScalarView()
			} else {
				current.append(scalar)
			}
		}
		parts.append(String(current))
		return parts
	}
}

nonisolated public struct GitBranches: Equatable, Sendable {
	public var local: [String] = []
	/// Branches of remotes without a local one of the same name, as "remote/name".
	public var remote: [String] = []
	public var remotes: [String] = []
	/// Local branches with an upstream, which can be pulled.
	public var tracking: Set<String> = []

	public init() {}

	/// `refs` are full names from `refs/heads` and `refs/remotes`.
	public init(refs: [String], remotes: [String]) {
		self.remotes = remotes
		local = refs.filter { $0.hasPrefix("refs/heads/") }.map { String($0.dropFirst(11)) }
		let names = Set(local)
		remote = refs.filter { $0.hasPrefix("refs/remotes/") }.map { String($0.dropFirst(13)) }.filter { branch in
			// A remote's own name may contain a slash.
			guard let remote = remotes.filter({ branch.hasPrefix($0 + "/") }).max(by: { $0.count < $1.count })
			else { return false }
			let name = String(branch.dropFirst(remote.count + 1))
			return name != "HEAD" && !names.contains(name)
		}
	}
}

/// A branch Git did not delete, because its commits are not merged.
nonisolated public struct GitUnmergedBranch: Equatable, Sendable {
	public let commit: String
	/// Commits no other branch has, here or on a remote.
	public let onlyHere: Int
}

nonisolated public struct GitStash: Equatable, Sendable {
	public let ref: String
	public let message: String
	public let date: Date
}

/// A failed Git command with what Git (or a hook) said.
nonisolated public struct GitFailure: Error, Equatable, Sendable {
	/// Empty when git could not start or ran out of time.
	public let message: String
	/// The exit code, nil when Git did not run to its end.
	public var status: Int32?
}

/// The commands of the Git panel. All of them wait for git (call off the main thread) and
/// work in the repository's root.
nonisolated extension GitTool {
	/// The root of the working tree containing `folder`, nil outside a repository.
	public func repositoryRoot(of folder: URL) -> URL? {
		let path = text(["rev-parse", "--show-toplevel"], in: folder)?.trimmingCharacters(in: .newlines) ?? ""
		return path.isEmpty ? nil : URL(fileURLWithPath: path, isDirectory: true)
	}

	public func status(in root: URL, withIgnored: Bool = false) -> Result<GitStatus, GitFailure> {
		// `matching` names an ignored folder once instead of all its files.
		checked(["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all"] + (withIgnored ? ["--ignored=matching"] : []),
		        in: root).map(GitStatus.parse)
	}

	/// Whether Git leaves the file out by a rule of the project or of the user. Not one it already has.
	public func ignores(_ path: String, in root: URL) -> Bool {
		run(["check-ignore", "--quiet", "--", path], in: root)?.status == 0
	}

	/// How a file that HEAD does not have stands in Git, nil for an ignored one. Unlike `status` it never
	/// writes the index, so it can follow its changes.
	public func newFileKind(of file: URL) -> GitChange.Kind? {
		let arguments = ["--literal-pathspecs", "ls-files", "-t", "--cached", "--others", "--exclude-standard", "--", file.lastPathComponent]
		guard let tag = text(arguments, in: file.deletingLastPathComponent())?.first else { return nil }
		return tag == "?" ? .untracked : .added
	}

	/// Commits to push and to pull (as of the last fetch), nil without an upstream.
	public func syncCounts(in root: URL) -> (ahead: Int, behind: Int)? {
		guard let out = text(["rev-list", "--left-right", "--count", "HEAD...@{upstream}"], in: root) else { return nil }
		let counts = out.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
		return counts.count == 2 ? (counts[0], counts[1]) : nil
	}

	/// Adds the files as they are on disk (a removed one is removed from the index).
	public func stage(_ paths: [String], in root: URL) -> Result<Data, GitFailure> {
		checked(["--literal-pathspecs", "add", "-A", "--"] + paths, in: root)
	}

	public enum Side: Sendable { case ours, theirs }

	/// Resolves a conflicted file by taking one side whole, and adds it.
	public func resolve(_ path: String, keeping side: Side, in root: URL) -> Result<Data, GitFailure> {
		let result = checked(["--literal-pathspecs", "checkout", side == .ours ? "--ours" : "--theirs", "--", path], in: root)
		if case .failure = result { return result }
		return stage([path], in: root)
	}

	public func unstage(_ changes: [GitChange], in root: URL) -> Result<Data, GitFailure> {
		// Both sides of a rename, or the removal of the earlier file would stay staged.
		let paths = changes.flatMap { [$0.path] + ($0.original.map { [$0] } ?? []) }
		return checked(["--literal-pathspecs", "reset", "-q", "--"] + paths, in: root)
	}

	/// Returns a file to its state at HEAD. What is on disk goes to the Trash first, so
	/// nothing is lost for good.
	public func discard(_ change: GitChange, in root: URL,
	                    trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) })
		-> Result<Void, GitFailure> {
		guard change.canDiscard else { return .failure(GitFailure(message: "")) }
		// Of a rename the earlier path too: a new file may stand there.
		for path in [change.path] + (change.original.map { [$0] } ?? []) {
			guard let file = Self.discardTarget(path, in: root) else { return .failure(GitFailure(message: "")) }
			// `attributesOfItem` also sees a dangling symbolic link.
			guard (try? FileManager.default.attributesOfItem(atPath: file.path)) != nil else { continue }
			do {
				try trash(file)
			} catch {
				return .failure(GitFailure(message: error.localizedDescription))
			}
		}
		if change.kind == .untracked { return .success(()) }
		if case .failure(let failure) = unstage([change], in: root) { return .failure(failure) }
		// Only files known to HEAD can be checked out, an added or renamed-to one is not.
		let old = change.original ?? change.path
		guard (try? checked(["cat-file", "-e", "HEAD:" + old], in: root).get()) != nil else { return .success(()) }
		return checked(["--literal-pathspecs", "checkout", "-q", "HEAD", "--", old], in: root).map { _ in () }
	}

	/// The file a status path names, nil when it could leave the repository or touch Git's own
	/// directory: a `..` or `.git` component, or a parent folder that is a link out of the root.
	static func discardTarget(_ path: String, in root: URL) -> URL? {
		let components = path.split(separator: "/", omittingEmptySubsequences: false)
		guard !path.isEmpty, !components.contains(where: { $0 == ".." || $0 == "." || $0.lowercased() == ".git" }) else { return nil }
		let file = root.appendingPathComponent(path)
		let base = root.resolvingSymlinksInPath().standardizedFileURL.path
		let parent = file.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
		return parent == base || parent.hasPrefix(base + "/") ? file : nil
	}

	/// Commits the index. The project's hooks run, so it may take long.
	public func commit(message: String, amend: Bool, in root: URL,
	                   cancel: CancelToken? = nil) -> Result<Data, GitFailure> {
		checked(["commit", "-q", "-m", message] + (amend ? ["--amend"] : []), in: root, timeout: 600, cancel: cancel)
	}

	/// The files whose version for the next commit still has the markers of a conflict, also when
	/// only some of them were deleted.
	public func stagedConflicts(in root: URL) -> [String] {
		// Only changed lines count, and no program configured in the repository runs.
		let arguments = ["diff", "--cached", "--name-only", "-z", "--no-renames", "--no-relative", "--no-ext-diff", "--no-textconv",
		                 "--diff-filter=d", "-G^<<<<<<<"]
		return (text(arguments, in: root) ?? "").split(separator: "\0").map(String.init).filter { path in
			guard let data = try? checked(["cat-file", "blob", ":" + path], in: root).get(), data.count <= 8 << 20 else { return false }
			// Without the CR of a CRLF, which Swift would join with the line feed.
			let lines = data.split(separator: 0x0A, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
			guard let segments = MergeConflicts.parse(lines) else { return true }
			return segments.contains { if case .conflict = $0 { true } else { false } }
		}
	}

	/// Runs a command that commits, unless `stagedConflicts` finds files: then these are the result.
	public func withoutConflicts(in root: URL, _ command: () -> Result<Data, GitFailure>) -> Result<[String], GitFailure> {
		let marked = stagedConflicts(in: root)
		return marked.isEmpty ? command().map { _ in [] } : .success(marked)
	}

	public func branches(in root: URL) -> GitBranches {
		let refs = lines(["for-each-ref", "--format=%(refname)%1f%(upstream)", "refs/heads", "refs/remotes"], in: root)
			.map { $0.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init) }
		var branches = GitBranches(refs: refs.compactMap(\.first), remotes: lines(["remote"], in: root))
		branches.tracking = Set(refs.filter { $0.count == 2 && !$0[1].isEmpty && $0[0].hasPrefix("refs/heads/") }.map { String($0[0].dropFirst(11)) })
		return branches
	}

	/// Git refuses when local changes would be overwritten.
	public func switchBranch(_ name: String, in root: URL) -> Result<Data, GitFailure> {
		checked(["switch", loudness, "--no-guess", name], in: root, timeout: 600)
	}

	/// A local branch following a branch of a remote ("remote/name").
	public func trackBranch(_ remoteBranch: String, in root: URL) -> Result<Data, GitFailure> {
		checked(["switch", loudness, "--track", remoteBranch], in: root, timeout: 600)
	}

	/// A new branch from the current commit. Local changes come along.
	public func createBranch(_ name: String, in root: URL) -> Result<Data, GitFailure> {
		checked(["switch", "-q", "-c", name], in: root, timeout: 600)
	}

	/// Deletes a local branch only when its commits are merged elsewhere, otherwise says what
	/// would be lost. Git's own message is translated, so the history is asked instead.
	public func deleteBranch(_ name: String, in root: URL) -> Result<GitUnmergedBranch?, GitFailure> {
		let ref = "refs/heads/" + name
		let result = checked(["branch", "-d", "--", name], in: root)
		guard case .failure = result, let commit = text(["rev-parse", "--verify", "-q", ref], in: root)?.trimmingCharacters(in: .whitespacesAndNewlines),
		      // Git compares with the upstream, or with HEAD without one.
		      let missing = commitCount([ref, "--not", hasUpstream(ref, in: root) ? ref + "@{upstream}" : "HEAD"], in: root), missing > 0,
		      let onlyHere = commitCount([ref, "--not", "--exclude=" + name, "--branches", "--remotes"], in: root)
		else { return result.map { _ in nil } }
		return .success(GitUnmergedBranch(commit: commit, onlyHere: onlyHere))
	}

	private func hasUpstream(_ ref: String, in root: URL) -> Bool {
		text(["rev-parse", "--verify", "-q", ref + "@{upstream}"], in: root) != nil
	}

	/// Deletes a branch with commits merged nowhere, if it still ends with the commit the user was told about.
	public func deleteUnmergedBranch(_ name: String, at commit: String, in root: URL) -> Result<Data, GitFailure> {
		let now = checked(["rev-parse", "--verify", "-q", "refs/heads/" + name], in: root)
		guard case .success(let data) = now, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == commit
		else { return .failure(GitFailure(message: "")) }
		return checked(["branch", "-D", "--", name], in: root)
	}

	/// Renames a local branch, which keeps its upstream. Git refuses a name that is taken.
	public func renameBranch(_ name: String, to newName: String, in root: URL) -> Result<Data, GitFailure> {
		checked(["branch", "-m", "--", name, newName], in: root)
	}

	/// Moves a branch that is not checked out forward to its upstream, without touching any file.
	/// Without a "+" in the refspec Git refuses when the branches have diverged.
	public func pullBranch(_ name: String, in root: URL, cancel: CancelToken? = nil) -> Result<Data, GitFailure> {
		let upstream = lines(["for-each-ref", "--format=%(upstream:remotename)%1f%(upstream:remoteref)", "refs/heads/" + name], in: root)
			.first?.split(separator: "\u{1f}").map(String.init) ?? []
		guard upstream.count == 2 else { return .failure(GitFailure(message: "")) }
		return checked(["fetch", loudness, "--", upstream[0], upstream[1] + ":refs/heads/" + name], in: root, timeout: 600, cancel: cancel, isTransfer: true)
	}

	/// Merges a local branch into the current one. Conflicts stay in the files and the merge
	/// stays open until it is committed or aborted.
	public func merge(_ name: String, in root: URL) -> Result<Data, GitFailure> {
		checked(["merge", "--no-edit", "refs/heads/" + name], in: root, timeout: 600)
	}

	/// Replays the current branch on top of a local branch. Conflicts stop it and leave the
	/// rebase open.
	public func rebase(onto name: String, in root: URL) -> Result<Data, GitFailure> {
		checked(["rebase", "refs/heads/" + name], in: root, timeout: 600)
	}

	public enum RebaseStep: String, Sendable { case `continue`, skip, abort }

	public func rebase(_ step: RebaseStep, in root: URL) -> Result<Data, GitFailure> {
		checked(["-c", "core.editor=true", "rebase", "--" + step.rawValue], in: root, timeout: 600)
	}

	/// How many commits of the remote branch the current one would rewrite by a rebase onto
	/// `name`: those already pushed.
	public func pushedCommitsRewritten(onto name: String, upstream: String, in root: URL) -> Int {
		commitCount(["refs/heads/" + name + "..refs/remotes/" + upstream], in: root) ?? 0
	}

	public func abortMerge(in root: URL) -> Result<Data, GitFailure> {
		checked(["merge", "--abort"], in: root)
	}

	// MARK: Stash

	/// Only `stash@{n}` is accepted, nothing a user or a message could turn into an option.
	public static func isStashRef(_ ref: String) -> Bool {
		guard ref.hasPrefix("stash@{"), ref.hasSuffix("}") else { return false }
		let index = ref.dropFirst(7).dropLast()
		return !index.isEmpty && index.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 } // `Int` would take "-1" and "+1
	}

	public func stashList(in root: URL) -> [GitStash] {
		lines(["stash", "list", "--format=%gd%x1f%gs%x1f%ct"], in: root).compactMap { line in
			let parts = line.split(separator: "\u{1f}", omittingEmptySubsequences: false)
			guard parts.count == 3, let time = TimeInterval(parts[2]) else { return nil }
			return GitStash(ref: String(parts[0]), message: String(parts[1]), date: Date(timeIntervalSince1970: time))
		}
	}

	public func stashPush(message: String, includeUntracked: Bool, in root: URL) -> Result<Data, GitFailure> {
		checked(["stash", "push"] + (includeUntracked ? ["--include-untracked"] : []) + (message.isEmpty ? [] : ["-m", message]),
		        in: root, timeout: 600)
	}

	/// The changes of a stash as a patch, with its untracked files when it has any.
	public func stashPatch(_ ref: String, in root: URL) -> Result<Data, GitFailure> {
		guard Self.isStashRef(ref) else { return .failure(GitFailure(message: "")) }
		// Plain text, and no program configured in the repository runs.
		let show = ["stash", "show", "-p", "--no-color", "--no-ext-diff", "--no-textconv"]
		let full = checked(show + ["--include-untracked", ref], in: root)
		if case .success = full { return full }
		return checked(show + [ref], in: root)
	}

	public enum StashAction: String, Sendable { case apply, pop, drop }

	public func stash(_ action: StashAction, _ ref: String, in root: URL) -> Result<Data, GitFailure> {
		guard Self.isStashRef(ref) else { return .failure(GitFailure(message: "")) }
		return checked(["stash", action.rawValue, ref], in: root, timeout: 600)
	}

	public func fetch(in root: URL, cancel: CancelToken? = nil) -> Result<Data, GitFailure> {
		checked(["fetch", loudness, "--all", "--prune"], in: root, timeout: 600, cancel: cancel, isTransfer: true)
	}

	/// The commits only one side has, when neither can just move forward to the other.
	public struct Divergence: Equatable, Sendable {
		public let ahead: Int
		public let behind: Int
	}

	/// Only moves the branch forward: it never merges or rebases on its own. When both sides have
	/// commits of their own, they are the result and the branch stays.
	public func pull(in root: URL, cancel: CancelToken? = nil) -> Result<Divergence?, GitFailure> {
		let result = checked(["-c", "pull.rebase=false", "pull", loudness, "--ff-only"], in: root, timeout: 600, cancel: cancel, isTransfer: true)
		// The words of Git may be translated, but 128 is no failed fetch (1): what was fetched can be counted.
		if case .failure(let failure) = result, failure.status == 128, let counts = syncCounts(in: root), counts.ahead > 0, counts.behind > 0 {
			return .success(Divergence(ahead: counts.ahead, behind: counts.behind))
		}
		return result.map { _ in nil }
	}

	public enum Integration: Sendable { case merge, rebase }

	/// Joins the current branch with what was fetched of its upstream. A conflict stays open as in
	/// `merge` and `rebase(onto:)`.
	public func integrateUpstream(_ way: Integration, in root: URL) -> Result<Data, GitFailure> {
		checked(way == .merge ? ["merge", "--ff", "--no-edit", "@{upstream}"] : ["rebase", "@{upstream}"], in: root, timeout: 600)
	}

	/// Pushes the current branch, never by force. `publish` is the remote and name of a
	/// branch without an upstream, which it gets.
	public func push(publish: (remote: String, branch: String)? = nil, in root: URL,
	                 cancel: CancelToken? = nil) -> Result<Data, GitFailure> {
		let target = publish.map { ["-u", $0.remote, "refs/heads/" + $0.branch] } ?? []
		return checked(["push", loudness] + target, in: root, timeout: 600, cancel: cancel, isTransfer: true)
	}

	/// Pushes the local branch to a chosen branch of a remote, never by force: full ref names
	/// leave no way to a forced update or a deletion.
	public func push(_ branch: String, to remote: String, branch target: String, setUpstream: Bool, in root: URL,
	                 cancel: CancelToken? = nil) -> Result<Data, GitFailure> {
		checked(["push", loudness] + (setUpstream ? ["-u"] : []) + ["--", remote, "refs/heads/" + branch + ":refs/heads/" + target],
		        in: root, timeout: 600, cancel: cancel, isTransfer: true)
	}

	/// Every address the remotes are fetched from or pushed to, each once.
	public func remoteAddresses(in root: URL) -> [String] {
		let addresses = lines(["remote", "-v"], in: root).compactMap { line -> String? in
			let parts = line.split(separator: "\t", maxSplits: 1)
			guard parts.count == 2, let end = parts[1].range(of: " (", options: .backwards) else { return nil }
			return String(parts[1][..<end.lowerBound])
		}
		return addresses.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
	}

	/// The remotes with the address they are fetched from.
	public func remoteList(in root: URL) -> [GitRemote] {
		lines(["remote", "-v"], in: root).compactMap { line in
			let parts = line.split(separator: "\t", maxSplits: 1)
			guard parts.count == 2, let end = parts[1].range(of: " (fetch)") else { return nil }
			return GitRemote(name: String(parts[0]), address: String(parts[1][..<end.lowerBound]))
		}
	}

	public func addRemote(_ name: String, address: String, in root: URL) -> Result<Data, GitFailure> {
		checked(["remote", "add", "--", name, address], in: root)
	}

	/// Whether the server answers and lets the user read the repository.
	public func reachRemote(_ address: String, in root: URL, cancel: CancelToken? = nil) -> Result<Data, GitFailure> {
		checked(["ls-remote", "--quiet", "--", address, "HEAD"], in: root, timeout: 20, cancel: cancel)
	}

	/// Also renames the remote's branches kept here and moves the upstreams to them.
	public func renameRemote(_ name: String, to newName: String, in root: URL) -> Result<Data, GitFailure> {
		checked(["remote", "rename", "--", name, newName], in: root)
	}

	/// A separately set push address stays as it is.
	public func setRemoteAddress(_ address: String, of name: String, in root: URL) -> Result<Data, GitFailure> {
		checked(["remote", "set-url", "--", name, address], in: root)
	}

	/// Also drops the remote's branches kept here and the upstreams that point to them.
	public func removeRemote(_ name: String, in root: URL) -> Result<Data, GitFailure> {
		checked(["remote", "remove", "--", name], in: root)
	}

	public func lastMessage(in root: URL) -> String? {
		text(["log", "-1", "--format=%B"], in: root)?.trimmingCharacters(in: .whitespacesAndNewlines)
	}

	/// The committed content of a file, nil when HEAD has none.
	public func headContents(path: String, in root: URL) -> Data? {
		try? checked(["cat-file", "blob", "HEAD:" + path], in: root).get()
	}

	/// The content of a file in a branch or commit, nil when it has none there.
	public func contents(path: String, at ref: String, in root: URL) -> Data? {
		guard !ref.hasPrefix("-") else { return nil }
		return try? checked(["cat-file", "blob", ref + ":" + path], in: root).get()
	}

	/// What a command wrote, nil when it failed.
	func text(_ arguments: [String], in root: URL) -> String? {
		(try? checked(arguments, in: root).get()).map { String(decoding: $0, as: UTF8.self) }
	}

	/// The lines of `text` that are not empty, none when the command failed.
	func lines(_ arguments: [String], in root: URL) -> [String] {
		(text(arguments, in: root) ?? "").split(separator: "\n").map(String.init)
	}

	/// How many commits `rev-list` finds, nil when it failed.
	func commitCount(_ arguments: [String], in root: URL) -> Int? {
		text(["rev-list", "--count"] + arguments + ["--"], in: root)
			.flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
	}

	/// Quiet, or with the progress somebody waits for: `-q` would leave most of it out.
	private var loudness: String { onProgress == nil ? "-q" : "--progress" }

	func checked(_ arguments: [String], in directory: URL, timeout: TimeInterval = 30, input: Data? = nil,
	             cancel: CancelToken? = nil, isTransfer: Bool = false) -> Result<Data, GitFailure> {
		var read: (@Sendable (Data) -> Void)?
		if let onProgress {
			let progress = GitProgress(isTransfer: isTransfer, report: onProgress)
			read = { progress.read($0) }
		}
		guard let output = run(arguments, in: directory, timeout: timeout, onStderr: read, input: input, cancel: cancel) else {
			return .failure(GitFailure(message: ""))
		}
		guard output.status == 0 else {
			// Hooks often report on the standard output.
			let text = [GitProgress.withoutProgress(String(decoding: output.stderr, as: UTF8.self)), String(decoding: output.stdout, as: UTF8.self)]
				.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
			return .failure(GitFailure(message: text, status: output.status))
		}
		return .success(output.stdout)
	}
}
