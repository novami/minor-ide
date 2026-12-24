import XCTest
@testable import MinorIDE

final class GitRebaseTests: XCTestCase {
	private var root: URL!
	private var git: GitTool!

	override func setUpWithError() throws {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rebase-" + UUID().uuidString)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		root = folder.resolvingSymlinksInPath()
		git = GitTool(path: GitTool.testPath, environment: [
			"HOME": root.path, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
			"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
			"GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com",
			// A configured editor must not take part.
			"GIT_EDITOR": "false",
		])
		XCTAssertEqual(git.run(["init", "-q", "-b", "main"], in: root)?.status, 0)
	}

	override func tearDownWithError() throws {
		try FileManager.default.removeItem(at: root)
	}

	/// A commit that adds the file `name`.
	@discardableResult
	private func commit(_ name: String, message: String? = nil) throws -> String {
		try Data((name + "\n").utf8).write(to: root.appendingPathComponent(name))
		_ = try git.stage([name], in: root).get()
		_ = try git.commit(message: message ?? name, amend: false, in: root).get()
		return String(decoding: try git.checked(["rev-parse", "HEAD"], in: root).get(), as: UTF8.self)
			.trimmingCharacters(in: .whitespacesAndNewlines)
	}

	private func subjects() throws -> [String] {
		try git.log(in: root).get().map(\.subject).reversed()
	}

	/// A base commit `a` and `b`, `c`, `d` after it.
	private func history() throws -> (base: String, plan: GitRebaseTodo) {
		let base = try commit("a")
		for name in ["b", "c", "d"] { try commit(name) }
		let commits = try git.rebaseCommits(since: base, in: root).get()
		return (base, GitRebaseTodo(entries: commits.map { GitRebaseTodo.Entry(hash: $0.hash, subject: $0.subject) }))
	}

	func testReorderDropAndFixup() throws {
		let (base, history) = try history()
		var plan = history
		XCTAssertEqual(plan.entries.map(\.subject), ["b", "c", "d"])
		// d first, b dropped, c folded into d.
		plan.entries = [plan.entries[2], plan.entries[0], plan.entries[1]]
		plan.entries[1].action = .drop
		plan.entries[2].action = .fixup
		_ = try git.rebase(since: base, plan: plan, in: root).get()
		XCTAssertEqual(try subjects(), ["a", "d"])
		let files = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { !$0.hasPrefix(".") }.sorted()
		XCTAssertEqual(files, ["a", "c", "d"])
	}

	func testSquashKeepsBothMessages() throws {
		let (base, plan) = try history()
		var squash = plan
		squash.entries[1].action = .squash
		_ = try git.rebase(since: base, plan: squash, in: root).get()
		XCTAssertEqual(try subjects(), ["a", "b", "d"])
		XCTAssertEqual(git.message(of: try git.log(in: root).get()[1].hash, in: root), "b\n\nc")
	}

	func testRewordKeepsTextAsWritten() throws {
		let (base, plan) = try history()
		let text = "Oprava “příliš žluťoučký” kůň's \"x\" $(touch pwned) `id`\n\n# not a comment\n  indented; rm -rf /"
		var reword = plan
		reword.entries[1].action = .reword
		reword.entries[1].message = text
		_ = try git.rebase(since: base, plan: reword, in: root).get()
		XCTAssertEqual(try subjects(), ["a", "b", "Oprava “příliš žluťoučký” kůň's \"x\" $(touch pwned) `id`", "d"])
		let hash = try git.log(in: root).get()[1].hash
		XCTAssertEqual(git.message(of: hash, in: root), text)
		XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("pwned").path))
	}

	func testRefusals() throws {
		let (base, plan) = try history()
		func problem(_ change: (inout GitRebaseTodo) -> Void) -> GitRebaseTodo.Problem? {
			var copy = plan
			change(&copy)
			return copy.problem
		}
		XCTAssertNil(plan.problem)
		XCTAssertEqual(problem { $0.entries[0].action = .squash }, .nothingToSquashInto)
		XCTAssertEqual(problem { $0.entries[0].action = .drop; $0.entries[1].action = .fixup }, .nothingToSquashInto)
		XCTAssertEqual(problem { $0.entries[1].action = .reword; $0.entries[1].message = " \n" }, .emptyMessage)
		XCTAssertEqual(problem { $0.entries = [] }, .noCommits)
		XCTAssertEqual(problem { $0.entries[0] = .init(hash: "-abc", subject: "x") }, .invalidHash)

		// A plan of other commits than HEAD's is not run.
		var stale = plan
		stale.entries.removeLast()
		if case .success = git.rebase(since: base, plan: stale, in: root) { XCTFail("ran a stale plan") }
		XCTAssertEqual(try subjects(), ["a", "b", "c", "d"])

		XCTAssertEqual(git.rebaseCommits(since: "main", in: root).failure, .invalidBase)
		let head = String(decoding: try git.checked(["rev-parse", "HEAD"], in: root).get(), as: UTF8.self)
			.trimmingCharacters(in: .whitespacesAndNewlines)
		XCTAssertEqual(git.rebaseCommits(since: head, in: root).failure, .noCommits)
		XCTAssertEqual(git.rebaseCommits(since: String(repeating: "a", count: 40), in: root).failure, .notAncestor)
	}

	func testPushedCommitsInRange() throws {
		let (base, _) = try history()
		let commits = try git.rebaseCommits(since: base, in: root).get()
		// The remote has a and b.
		_ = try git.checked(["update-ref", "refs/remotes/origin/main", commits[0].hash], in: root).get()
		XCTAssertEqual(git.pushedCommits(since: base, upstream: "origin/main", in: root), 1)
		XCTAssertEqual(git.pushedCommits(since: base, upstream: "origin/none", in: root), 0)
		XCTAssertEqual(git.pushedCommits(since: "main", upstream: "origin/main", in: root), 0)
	}

	func testWholeHistoryStartsWithTheFirstCommit() throws {
		_ = try history()
		let commits = try git.rebaseCommits(since: nil, in: root).get()
		XCTAssertEqual(commits.map(\.subject), ["a", "b", "c", "d"])
		_ = try git.checked(["update-ref", "refs/remotes/origin/main", commits[1].hash], in: root).get()
		XCTAssertEqual(git.pushedCommits(since: nil, upstream: "origin/main", in: root), 2)
		var plan = GitRebaseTodo(entries: commits.map { .init(hash: $0.hash, subject: $0.subject) }, isWholeHistory: true)
		// b goes first, a is folded into it, c gets another message.
		plan.entries.swapAt(0, 1)
		plan.entries[1].action = .fixup
		plan.entries[2].action = .reword
		plan.entries[2].message = "new c"
		XCTAssertNil(plan.problem)
		_ = try git.rebase(since: nil, plan: plan, in: root).get()
		XCTAssertEqual(try subjects(), ["b", "new c", "d"])
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { !$0.hasPrefix(".") }.sorted(), ["a", "b", "c", "d"])

		for index in plan.entries.indices { plan.entries[index].action = .drop }
		XCTAssertEqual(plan.problem, .nothingLeft)
	}

	func testAShallowCloneHasNoFirstCommit() throws {
		_ = try history()
		let copy = root.appendingPathComponent("copy")
		_ = try git.checked(["clone", "-q", "--depth", "2", "file://" + root.path, copy.path], in: root).get()
		XCTAssertEqual(git.rebaseCommits(since: nil, in: copy).failure, .noCommits)
	}

	func testMergeCommitIsRefused() throws {
		let base = try commit("a")
		_ = git.run(["checkout", "-q", "-b", "side"], in: root)
		try commit("s")
		_ = git.run(["checkout", "-q", "main"], in: root)
		try commit("m")
		XCTAssertEqual(git.run(["merge", "--no-ff", "-q", "-m", "merge", "side"], in: root)?.status, 0)
		XCTAssertEqual(git.rebaseCommits(since: base, in: root).failure, .hasMerges)
	}

	func testConflictLeavesTheRebaseOpenToAbort() throws {
		let base = try commit("a")
		try Data("one\n".utf8).write(to: root.appendingPathComponent("f"))
		_ = try git.stage(["f"], in: root).get()
		_ = try git.commit(message: "f1", amend: false, in: root).get()
		try Data("two\n".utf8).write(to: root.appendingPathComponent("f"))
		_ = try git.stage(["f"], in: root).get()
		_ = try git.commit(message: "f2", amend: false, in: root).get()
		let commits = try git.rebaseCommits(since: base, in: root).get()
		// f2 without f1 does not apply to the file.
		var plan = GitRebaseTodo(entries: commits.map { .init(hash: $0.hash, subject: $0.subject) })
		plan.entries[0].action = .drop
		if case .success = git.rebase(since: base, plan: plan, in: root) { XCTFail("no conflict") }
		XCTAssertEqual(git.rebaseCommits(since: base, in: root).failure, .inProgress)
		_ = try git.rebase(.abort, in: root).get()
		XCTAssertEqual(try subjects(), ["a", "f1", "f2"])
	}
}

private extension Result {
	var failure: Failure? {
		if case .failure(let error) = self { return error }
		return nil
	}
}
