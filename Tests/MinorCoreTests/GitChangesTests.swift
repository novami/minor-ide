import XCTest
@testable import MinorIDE

final class GitChangesTests: XCTestCase {
	private var root: URL!
	private var git: GitTool!

	override func setUpWithError() throws {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("git-" + UUID().uuidString)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		root = folder.resolvingSymlinksInPath()
		// Nothing of the developer's own configuration (signing, hooks) takes part.
		git = GitTool(path: "/usr/bin/git", environment: [
			"HOME": root.path, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
			"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
			"GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com",
		])
		XCTAssertEqual(git.run(["init", "-q", "-b", "main"], in: root)?.status, 0)
	}

	override func tearDownWithError() throws {
		try FileManager.default.removeItem(at: root)
	}

	private func write(_ path: String, _ text: String) throws {
		try Data(text.utf8).write(to: root.appendingPathComponent(path))
	}

	private func read(_ path: String) -> String? {
		try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
	}

	private func changes() throws -> [GitChange] { try git.status(in: root).get().changes }

	private func discard(_ change: GitChange) throws {
		try git.discard(change, in: root, trash: { try FileManager.default.removeItem(at: $0) }).get()
	}

	func testStageUnstageAndCommit() throws {
		try write("a b*.txt", "one\n")
		XCTAssertEqual(try changes(), [GitChange(path: "a b*.txt", original: nil, kind: .untracked, staging: .none,
		                                         isSubmodule: false)])
		_ = try git.stage(["a b*.txt"], in: root).get()
		XCTAssertEqual(try changes().map(\.staging), [.full])
		// Unstaging works before the first commit too.
		_ = try git.unstage(try changes(), in: root).get()
		XCTAssertEqual(try changes().map(\.kind), [.untracked])
		_ = try git.stage(["a b*.txt"], in: root).get()
		_ = try git.commit(message: "# first", amend: false, in: root).get()
		XCTAssertEqual(try changes(), [])
		XCTAssertEqual(git.lastMessage(in: root), "# first")
		XCTAssertEqual(try git.status(in: root).get().branch, "main")

		try write("a b*.txt", "two\n")
		_ = try git.stage(["a b*.txt"], in: root).get()
		try write("a b*.txt", "three\n")
		XCTAssertEqual(try changes().map(\.staging), [.partial])
		XCTAssertEqual(git.headContents(path: "a b*.txt", in: root), Data("one\n".utf8))
	}

	func testDiscard() throws {
		try write("kept.txt", "kept\n")
		try write("moved.txt", "moved\nfile\n")
		_ = try git.stage(["kept.txt", "moved.txt"], in: root).get()
		_ = try git.commit(message: "first", amend: false, in: root).get()
		try write("kept.txt", "changed\n")
		XCTAssertEqual(git.run(["mv", "moved.txt", "renamed.txt"], in: root)?.status, 0)
		try write("new.txt", "new\n")
		try write("added.txt", "added\n")
		_ = try git.stage(["added.txt"], in: root).get()
		let list = try changes()
		XCTAssertEqual(list.map(\.kind), [.added, .modified, .untracked, .renamed])
		XCTAssertEqual(list.last?.original, "moved.txt")
		for change in list { try discard(change) }
		XCTAssertEqual(try changes(), [])
		XCTAssertEqual(read("kept.txt"), "kept\n")
		XCTAssertEqual(read("moved.txt"), "moved\nfile\n")
		XCTAssertNil(read("added.txt"))
	}

	func testConflictAndCommitFailure() throws {
		let status = GitStatus.parse(Data(("# branch.head (detached)\0"
			+ "u UU N... 100644 100644 100644 100644 a b c x y.txt\0").utf8))
		XCTAssertNil(status.branch)
		XCTAssertEqual(status.changes.map(\.path), ["x y.txt"])
		XCTAssertEqual(status.changes.map(\.canDiscard), [false])
		guard case .failure(let failure) = git.commit(message: "empty", amend: false, in: root) else {
			return XCTFail("nothing to commit")
		}
		XCTAssertFalse(failure.message.isEmpty)
	}
}
