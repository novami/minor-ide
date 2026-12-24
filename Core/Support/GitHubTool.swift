import Foundation

/// A pull request of the repository on GitHub.
nonisolated public struct PullRequest: Equatable, Sendable {
	public enum Checks: Sendable { case none, running, passed, failed }

	public let number: Int
	public let title: String
	public let body: String
	public let author: String
	public let branch: String
	public let base: String
	public let isDraft: Bool
	/// Its branch lies in another repository, so its author may not be able to write to this one.
	public let isFromFork: Bool
	public let updated: Date?
	public let url: URL?
	public let checks: Checks
}

/// The user's `gh`, which signs in to GitHub by itself: the app never sees the token. Callers check the
/// project's trust first, `gh` runs Git in the repository.
nonisolated public struct GitHubTool: Sendable {
	public enum Failure: Error, Equatable, Sendable {
		case notInstalled
		/// What `gh` said. Empty when it did not start or finish.
		case message(String)
	}

	let path: String
	/// Of `GitTool`, with the settings a repository must not change.
	let environment: [String: String]

	public init(path: String, git: GitTool) {
		self.path = path
		environment = git.environment.merging(["GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1", "NO_COLOR": "1"]) { $1 }
	}

	private func run(_ arguments: [String], in root: URL, timeout: TimeInterval = 60) -> Result<Data, Failure> {
		guard let output = ToolProcess.run(path, arguments, environment: environment, directory: root, timeout: timeout, limit: 32 << 20) else { return .failure(.message("")) }
		guard output.status == 0 else {
			return .failure(.message(String(String(decoding: output.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).prefix(1000))))
		}
		return .success(output.stdout)
	}

	/// The open ones, the latest changed first.
	public func pullRequests(in root: URL) -> Result<[PullRequest], Failure> {
		run(["pr", "list", "--state", "open", "--limit", "100", "--json",
		     "number,title,body,author,headRefName,baseRefName,isDraft,isCrossRepository,updatedAt,url,statusCheckRollup"], in: root)
			.flatMap { Self.pullRequests($0).map(Result.success) ?? .failure(.message("")) }
	}

	/// Nil for something else than a list.
	static func pullRequests(_ data: Data) -> [PullRequest]? {
		guard let list = try? JSONDecoder().decode(JSONValue.self, from: data).arrayValue else { return nil }
		return list.compactMap { item in
			guard let number = item["number"]?.doubleValue.flatMap({ Int(exactly: $0) }), number > 0 else { return nil }
			func text(_ key: String) -> String { item[key]?.stringValue ?? "" }
			let url = URL(string: text("url")).flatMap { $0.scheme == "https" ? $0 : nil }
			return PullRequest(number: number, title: text("title"), body: text("body"), author: item["author"]?["login"]?.stringValue ?? "",
			                   branch: text("headRefName"), base: text("baseRefName"), isDraft: item["isDraft"] == true, isFromFork: item["isCrossRepository"] != false,
			                   updated: try? Date(text("updatedAt"), strategy: .iso8601), url: url,
			                   checks: checks(item["statusCheckRollup"]?.arrayValue ?? []))
		}.sorted { ($0.updated ?? .distantPast) > ($1.updated ?? .distantPast) }
	}

	/// The latest run of each check counts. A commit status has a `state`, a check run a `conclusion`.
	private static func checks(_ list: [JSONValue]) -> PullRequest.Checks {
		var latest: [String: (started: String, state: String)] = [:]
		for check in list {
			let name = check["name"]?.stringValue ?? check["context"]?.stringValue ?? "", started = check["startedAt"]?.stringValue ?? ""
			let conclusion = check["conclusion"]?.stringValue ?? ""
			let state = check["state"]?.stringValue ?? (conclusion.isEmpty ? "PENDING" : conclusion)
			if let known = latest[name], known.started > started { continue }
			latest[name] = (started, state)
		}
		let states = latest.values.map(\.state)
		if states.isEmpty { return .none }
		if states.contains(where: { ["FAILURE", "ERROR", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE"].contains($0) }) { return .failed }
		return states.contains { ["PENDING", "EXPECTED"].contains($0) } ? .running : .passed
	}

	public func diff(_ number: Int, in root: URL) -> Result<Data, Failure> { run(["pr", "diff", String(number)], in: root) }

	/// Switches to the branch of the pull request, one of a fork too.
	public func checkOut(_ number: Int, in root: URL) -> Result<Data, Failure> { run(["pr", "checkout", String(number)], in: root, timeout: 600) }

	/// The page that opens a pull request from the branch, nil for a repository elsewhere.
	public static func newPullRequest(remote: String, branch: String) -> URL? {
		guard let match = remote.wholeMatch(of: #/(?:https:\/\/github\.com\/|git@github\.com:|ssh:\/\/git@github\.com\/)([\w.\-]+)\/([\w.\-]+?)(?:\.git)?\/?/#),
		      !branch.isEmpty, let name = branch.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(.init(charactersIn: "?#"))) else { return nil }
		return URL(string: "https://github.com/\(match.1)/\(match.2)/compare/\(name)?expand=1")
	}
}

/// A working copy of the repository.
nonisolated public struct GitWorktree: Equatable, Sendable {
	public let path: URL
	/// Nil with a detached HEAD.
	public let branch: String?
	public let commit: String
	/// The first one holds the repository and cannot be removed.
	public let isMain: Bool
	/// Its folder is gone.
	public let isMissing: Bool
}

nonisolated extension GitTool {
	public func worktrees(in root: URL) -> [GitWorktree] {
		guard let output = run(["worktree", "list", "--porcelain"], in: root), output.status == 0 else { return [] }
		return Self.worktrees(String(decoding: output.stdout, as: UTF8.self))
	}

	static func worktrees(_ text: String) -> [GitWorktree] {
		text.components(separatedBy: "\n\n").enumerated().compactMap { at, block in
			var values: [String: String] = [:]
			for line in block.split(separator: "\n") {
				let parts = line.split(separator: " ", maxSplits: 1)
				values[String(parts[0])] = parts.count > 1 ? String(parts[1]) : ""
			}
			guard let path = values["worktree"], values["bare"] == nil else { return nil }
			let branch = values["branch"].map { $0.hasPrefix("refs/heads/") ? String($0.dropFirst(11)) : $0 }
			return GitWorktree(path: URL(fileURLWithPath: path), branch: branch, commit: String((values["HEAD"] ?? "").prefix(8)), isMain: at == 0,
			                   isMissing: values["prunable"] != nil)
		}
	}

	/// A new working copy in `folder` with the branch, which is made from HEAD when there is none.
	public func addWorktree(_ folder: URL, branch: String, in root: URL) -> Result<Void, GitFailure> {
		guard let name = run(["check-ref-format", "--branch", branch], in: root), name.status == 0, !branch.hasPrefix("-") else { return .failure(GitFailure(message: "")) }
		let exists = run(["show-ref", "--verify", "--quiet", "refs/heads/" + branch], in: root)?.status == 0
		return worktree(exists ? ["add", "--", folder.path, branch] : ["add", "-b", branch, "--", folder.path], in: root)
	}

	/// Git refuses one with changes that are not committed.
	public func removeWorktree(_ worktree: GitWorktree, in root: URL) -> Result<Void, GitFailure> {
		worktree.isMissing ? self.worktree(["prune"], in: root) : self.worktree(["remove", "--", worktree.path.path], in: root)
	}

	private func worktree(_ arguments: [String], in root: URL) -> Result<Void, GitFailure> {
		guard let output = run(["worktree"] + arguments, in: root, timeout: 600) else { return .failure(GitFailure(message: "")) }
		return output.status == 0 ? .success(()) : .failure(GitFailure(message: String(decoding: output.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines), status: output.status))
	}
}
