import Foundation

/// The plan of an interactive rebase: what happens to each commit, oldest first.
nonisolated public struct GitRebaseTodo: Equatable, Sendable {
	public enum Action: String, CaseIterable, Sendable {
		case pick, reword, squash, fixup, drop
	}

	public struct Entry: Equatable, Sendable {
		public let hash: String
		public let subject: String
		public var action: Action
		/// The new message of a `reword`.
		public var message: String

		public init(hash: String, subject: String, action: Action = .pick, message: String = "") {
			self.hash = hash
			self.subject = subject
			self.action = action
			self.message = message
		}
	}

	public enum Problem: Error, Equatable, Sendable {
		case noCommits, invalidHash, nothingToSquashInto, emptyMessage, nothingLeft
	}

	public var entries: [Entry]
	/// The entries are all commits of the branch, there is none before them.
	public var isWholeHistory: Bool

	public init(entries: [Entry], isWholeHistory: Bool = false) {
		self.entries = entries
		self.isWholeHistory = isWholeHistory
	}

	public static func isHash(_ text: String) -> Bool { text.count == 40 && text.allSatisfy(\.isHexDigit) }

	/// What is wrong with the plan, nil when Git can run it.
	public var problem: Problem? {
		guard !entries.isEmpty else { return .noCommits }
		guard entries.allSatisfy({ Self.isHash($0.hash) }) else { return .invalidHash }
		var kept = false
		for entry in entries where entry.action != .drop {
			// A `squash` or `fixup` joins the commit before it.
			if !kept, entry.action == .squash || entry.action == .fixup { return .nothingToSquashInto }
			if entry.action == .reword, entry.message.allSatisfy(\.isWhitespace) { return .emptyMessage }
			kept = true
		}
		// Git would leave an empty commit without a message.
		return isWholeHistory && !kept ? .nothingLeft : nil
	}

	/// The file Git reads instead of its own list. A new message goes in as base64 of a pipe into
	/// `git commit --amend`, so no text of a commit reaches a shell as such, and nothing outside
	/// the repository has to stay around while the rebase waits for a conflict.
	public func text(git: String) -> String {
		var lines: [String] = []
		for entry in entries {
			let subject = entry.subject.filter { !$0.isNewline }
			switch entry.action {
			case .drop:
				lines.append("drop \(entry.hash) \(subject)")
			case .reword:
				lines.append("pick \(entry.hash) \(subject)")
				let message = Data(entry.message.utf8).base64EncodedString()
				lines.append("exec printf %s \(message) | base64 -d | \(Self.quoted(git)) commit --amend --no-verify --allow-empty -q -F -")
			default:
				lines.append("\(entry.action.rawValue) \(entry.hash) \(subject)")
			}
		}
		return lines.joined(separator: "\n") + "\n"
	}

	static func quoted(_ text: String) -> String {
		"'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
	}
}

/// Why the commits cannot be offered for a rebase.
nonisolated public enum GitRebaseRefusal: Error, Equatable, Sendable {
	case invalidBase, inProgress, detached, notAncestor, hasMerges, tooMany, noCommits, failed
}

nonisolated extension GitTool {
	/// The most commits one interactive rebase takes.
	public static let maxRebaseCommits = 100

	/// The commits after `base` up to HEAD, oldest first, nil stands for all from the first one. A history with merge commits is refused:
	/// the rebase would drop them without a word.
	public func rebaseCommits(since base: String?, in root: URL) -> Result<[GitCommit], GitRebaseRefusal> {
		guard base.map(GitRebaseTodo.isHash) ?? true else { return .failure(.invalidBase) }
		guard let dir = run(["rev-parse", "--git-path", "rebase-merge"], in: root), dir.status == 0,
		      let apply = run(["rev-parse", "--git-path", "rebase-apply"], in: root), apply.status == 0 else { return .failure(.failed) }
		for output in [dir, apply] {
			let path = String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
			let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)
			if FileManager.default.fileExists(atPath: url.path) { return .failure(.inProgress) }
		}
		guard run(["symbolic-ref", "-q", "HEAD"], in: root)?.status == 0 else { return .failure(.detached) }
		if let base {
			guard run(["merge-base", "--is-ancestor", base, "HEAD"], in: root)?.status == 0 else { return .failure(.notAncestor) }
		} else {
			// The oldest commit of a shallow clone only looks like the first one.
			guard text(["rev-parse", "--is-shallow-repository"], in: root)?.hasPrefix("false") == true else { return .failure(.noCommits) }
		}
		let range = base.map { $0 + "..HEAD" } ?? "HEAD"
		guard let merges = commitCount(["--merges", range], in: root), let all = commitCount([range], in: root) else { return .failure(.failed) }
		guard merges == 0 else { return .failure(.hasMerges) }
		guard all > 0 else { return .failure(.noCommits) }
		guard all <= Self.maxRebaseCommits else { return .failure(.tooMany) }
		guard let log = try? checked(["log", "-z", "--reverse", "--topo-order", "--format=" + Self.logFormat, range, "--"],
		                             in: root).get() else { return .failure(.failed) }
		let commits = Self.parseLog(log)
		// A commit that did not parse would be dropped by the rebase without a word.
		guard commits.count == all else { return .failure(.failed) }
		return .success(commits)
	}

	/// How many of the commits after `base` are already on the remote branch `upstream` (`origin/main`).
	public func pushedCommits(since base: String?, upstream: String, in root: URL) -> Int {
		guard base.map(GitRebaseTodo.isHash) ?? true else { return 0 }
		let range = (base.map { ["^" + $0] } ?? []) + ["HEAD"]
		guard let all = commitCount(range, in: root),
		      let local = commitCount(["^refs/remotes/" + upstream] + range, in: root) else { return 0 }
		return max(0, all - local)
	}

	/// The whole message of a commit.
	public func message(of hash: String, in root: URL) -> String? {
		guard GitRebaseTodo.isHash(hash) else { return nil }
		return text(["log", "-1", "--format=%B", hash, "--"], in: root)?.trimmingCharacters(in: .whitespacesAndNewlines)
	}

	/// Replays the commits after `base` as the plan says. A conflict stops it and leaves the rebase open,
	/// to continue, skip or abort as with a plain rebase. The old state stays in `ORIG_HEAD` and the reflog.
	public func rebase(since base: String?, plan: GitRebaseTodo, in root: URL) -> Result<Data, GitFailure> {
		var plan = plan
		plan.isWholeHistory = base == nil
		if let problem = plan.problem { return .failure(GitFailure(message: "\(problem)")) }
		// The plan has to be of the commits Git would replay, in any order.
		guard case .success(let commits) = rebaseCommits(since: base, in: root),
		      commits.map(\.hash).sorted() == plan.entries.map(\.hash).sorted() else {
			return .failure(GitFailure(message: Strings.interactiveRebase.changed))
		}
		guard let folder = TemporaryFiles.makeFolder() else { return .failure(GitFailure(message: "")) }
		defer { try? FileManager.default.removeItem(atPath: folder) }
		let todo = folder + "/todo", editor = folder + "/editor"
		do {
			try Data(plan.text(git: path).utf8).write(to: URL(fileURLWithPath: todo))
			try Data("#!/bin/sh\ncat \"$MINORIDE_TODO\" > \"$1\"\n".utf8).write(to: URL(fileURLWithPath: editor))
			guard chmod(editor, 0o700) == 0 else { return .failure(GitFailure(message: "")) }
		} catch {
			return .failure(GitFailure(message: error.localizedDescription))
		}
		var environment = self.environment
		environment["GIT_SEQUENCE_EDITOR"] = GitRebaseTodo.quoted(editor)
		environment["MINORIDE_TODO"] = todo
		// A squash takes the message Git combines.
		environment["GIT_EDITOR"] = "true"
		let tool = GitTool(path: path, environment: environment)
		return tool.checked(["-c", "core.editor=true", "-c", "rebase.autoSquash=false", "-c", "rebase.updateRefs=false",
		                     "rebase", "-i", "--no-autosquash", "--no-rebase-merges", base ?? "--root"],
		                    in: root, timeout: 600)
	}
}
