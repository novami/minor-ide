import XCTest
@testable import MinorIDE

final class GitHubToolTests: XCTestCase {
	func testReadsPullRequests() throws {
		let json = #"""
		[{"number":1,"title":"A","body":"b","author":{"login":"ann"},"headRefName":"x","baseRefName":"main","isDraft":true,"updatedAt":"2026-01-01T10:00:00Z","url":"javascript:x","statusCheckRollup":[]},
		 {"number":2,"title":"B","author":{"login":"bob"},"headRefName":"y","baseRefName":"main","isCrossRepository":false,"updatedAt":"2026-01-02T10:00:00Z","url":"https://github.com/o/r/pull/2",
		  "statusCheckRollup":[{"name":"t","conclusion":"FAILURE","startedAt":"2026-01-01T10:00:00Z"},{"name":"t","conclusion":"SUCCESS","startedAt":"2026-01-01T11:00:00Z"},{"context":"c","state":"SUCCESS"}]},
		 {"title":"no number"}]
		"""#
		XCTAssertNil(GitHubTool.pullRequests(Data("x".utf8)))
		let found = try XCTUnwrap(GitHubTool.pullRequests(Data(json.utf8)))
		XCTAssertEqual(found.map(\.number), [2, 1])
		XCTAssertEqual(found.map(\.checks), [.passed, .none])
		// What `gh` does not tell counts as a fork.
		XCTAssertEqual(found.map(\.isFromFork), [false, true])
		XCTAssertEqual(found.map { $0.url?.absoluteString }, ["https://github.com/o/r/pull/2", nil])
	}

	func testPageOfANewPullRequest() {
		for remote in ["https://github.com/o/r.git", "git@github.com:o/r.git", "ssh://git@github.com/o/r"] {
			XCTAssertEqual(GitHubTool.newPullRequest(remote: remote, branch: "a/b#c")?.absoluteString, "https://github.com/o/r/compare/a/b%23c?expand=1")
		}
		XCTAssertNil(GitHubTool.newPullRequest(remote: "https://example.com/o/r.git", branch: "a"))
		XCTAssertNil(GitHubTool.newPullRequest(remote: "https://github.com/o/r", branch: ""))
	}

	func testWorktrees() throws {
		let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("wt-" + UUID().uuidString)
		let root = base.appendingPathComponent("repo"), copy = base.appendingPathComponent("copy")
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: base) }
		let git = GitTool(path: GitTool.testPath, environment: ["PATH": "/usr/bin:/bin", "HOME": base.path])
		for arguments in [["init", "-q", "-b", "main"], ["-c", "user.name=a", "-c", "user.email=a@b.c", "commit", "-q", "--allow-empty", "-m", "x"]] {
			XCTAssertEqual(git.run(arguments, in: root)?.status, 0)
		}
		XCTAssertThrowsError(try git.addWorktree(copy, branch: "-x", in: root).get())
		try git.addWorktree(copy, branch: "topic/a", in: root).get()
		var all = git.worktrees(in: root)
		XCTAssertEqual(all.map(\.branch), ["main", "topic/a"])
		XCTAssertEqual(all.map(\.isMain), [true, false])
		// Changes that are not committed keep it.
		try Data("a".utf8).write(to: copy.appendingPathComponent("a"))
		XCTAssertThrowsError(try git.removeWorktree(all[1], in: root).get())
		try FileManager.default.removeItem(at: copy.appendingPathComponent("a"))
		try git.removeWorktree(all[1], in: root).get()
		all = git.worktrees(in: root)
		XCTAssertEqual(all.count, 1)
	}
}
