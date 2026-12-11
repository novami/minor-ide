import Foundation
import XCTest
@testable import MinorIDE

final class GitHeadTests: XCTestCase {
	func testParsesBranchAndDetachedHead() {
		XCTAssertEqual(GitHead.parse("ref: refs/heads/feature/x\n"), .branch("feature/x"))
		let hash = "3aac2b8f0c1d2e3f4a5b6c7d8e9f0a1b2c3d4e5f"
		XCTAssertEqual(GitHead.parse(hash + "\n")?.label, "3aac2b8")
		XCTAssertNil(GitHead.parse("garbage"))
	}

	func testFindsRepositoryAboveAndThroughGitFile() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("GitHeadTests-\(UUID().uuidString)")
		defer { try? FileManager.default.removeItem(at: root) }
		let sub = root.appendingPathComponent("repo/app/src")
		try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
		let git = root.appendingPathComponent("repo/.git")
		try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
		try "ref: refs/heads/main\n".write(to: git.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
		XCTAssertEqual(GitHead.read(for: sub), .branch("main"))

		// Worktree: `.git` is a file pointing to the real Git directory.
		let worktree = root.appendingPathComponent("wt")
		let wtGit = git.appendingPathComponent("worktrees/wt")
		try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
		try FileManager.default.createDirectory(at: wtGit, withIntermediateDirectories: true)
		try "ref: refs/heads/topic\n".write(to: wtGit.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
		try "gitdir: ../repo/.git/worktrees/wt\n".write(to: worktree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
		XCTAssertEqual(GitHead.read(for: worktree), .branch("topic"))
	}

	func testStopsAtTheRootOutsideRepositories() {
		// The temporary folder is not in a repository. Its URL's parents end in "/..".
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("no-repo-\(UUID().uuidString)")
		XCTAssertNil(GitHead.gitDirectory(for: folder))
	}
}

final class GitAddressTests: XCTestCase {
	func testAcceptsRemoteAddressesOnly() {
		for ok in ["https://github.com/a/b.git", "ssh://git@host:22/a/b", "git@github.com:a/b.git", "host:repo"] { XCTAssertTrue(GitAddress.isValid(ok)) }
		for bad in ["", "-uhttps://x", "ext::sh -c touch", "file:///tmp/x", "/tmp/repo", "https://", "a b:c"] { XCTAssertFalse(GitAddress.isValid(bad)) }
		for plain in ["http://host/a.git", "GIT://host/a"] { XCTAssertEqual(GitAddress.problem(plain), .unencrypted) }
		for secret in ["https://token@host/a", "https://u:p@host/a", "ssh://u:p@host/a"] { XCTAssertEqual(GitAddress.problem(secret), .secret) }
		XCTAssertEqual(GitAddress.folderName(for: "https://github.com/a/minor-ide.git/"), "minor-ide")
		XCTAssertEqual(GitAddress.folderName(for: "git@github.com:a/b.git"), "b")
	}
}

final class GitToolTests: XCTestCase {
	func testReadsCommittedContentsAndNothingForUntrackedFiles() throws {
		guard FileManager.default.isExecutableFile(atPath: "/usr/bin/git") else { return }
		let git = GitTool(path: "/usr/bin/git", environment: ProcessInfo.processInfo.environment)
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("GitToolTests-\(UUID().uuidString)")
		defer { try? FileManager.default.removeItem(at: root) }
		try FileManager.default.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
		let file = root.appendingPathComponent("src/a.txt")
		try "committed\n".write(to: file, atomically: true, encoding: .utf8)
		for args in [["init", "-q"], ["add", "."], ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "x"]] {
			XCTAssertEqual(git.run(args, in: root)?.status, 0)
		}
		try "changed\n".write(to: file, atomically: true, encoding: .utf8)
		XCTAssertEqual(git.headContents(of: file), Data("committed\n".utf8))
		let untracked = root.appendingPathComponent("src/new.txt")
		try "x".write(to: untracked, atomically: true, encoding: .utf8)
		XCTAssertNil(git.headContents(of: untracked))
	}
}

final class GitAuditTests: XCTestCase {
	func testCloneFolderNameIsNeverHidden() {
		XCTAssertEqual(GitAddress.folderName(for: "https://h/o/repo.GIT"), "repo")
		for bad in ["", ".", "..", ".git", ".GIT", ".config", "a/b"] { XCTAssertFalse(GitAddress.isSafeFolderName(bad)) }
		XCTAssertEqual(GitAddress.folderName(for: "https://h/o/.git.git"), ".git")
		XCTAssertTrue(GitAddress.isSafeFolderName("repo"))
	}

	func testGitIgnoresRepositoryConfigNamingPrograms() {
		let git = GitTool(path: "/usr/bin/git", environment: ["GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "a.b", "GIT_CONFIG_VALUE_0": "c"])
		XCTAssertEqual(git.environment["GIT_CONFIG_COUNT"], "3")
		XCTAssertEqual(git.environment["GIT_CONFIG_KEY_1"], "core.fsmonitor")
		XCTAssertEqual(git.environment["GIT_CONFIG_KEY_2"], "safe.bareRepository")
	}

	func testHeadIsNotTakenFromARepositoryAroundTheProject() throws {
		let outer = FileManager.default.temporaryDirectory.appendingPathComponent("outer-" + UUID().uuidString)
		defer { try? FileManager.default.removeItem(at: outer) }
		let project = outer.appendingPathComponent("app")
		try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
		try FileManager.default.createDirectory(at: outer.appendingPathComponent(".git"), withIntermediateDirectories: true)
		try "ref: refs/heads/main\n".write(to: outer.appendingPathComponent(".git/HEAD"), atomically: true, encoding: .utf8)
		XCTAssertNotNil(GitHead.read(for: project))
		XCTAssertNil(GitHead.read(for: project, within: project))
		XCTAssertNotNil(GitHead.read(for: outer, within: outer))
	}

	func testLogFieldsCannotShiftAndAStatusPathKeepsItsName() {
		let log = Data("\(String(repeating: "a", count: 40))\0na\u{1f}me\0100\0subject\0".utf8)
		let commits = GitTool.parseLog(log)
		XCTAssertEqual(commits.count, 1)
		XCTAssertEqual(commits.first?.author, "na\u{1f}me")
		// A space followed by a combining mark is not a Character of its own.
		let record = "? \u{301}a .."
		let status = GitStatus.parse(Data(record.utf8))
		XCTAssertEqual(status.changes.first?.path, "\u{301}a ..")
	}

	func testDiscardNeverLeavesTheRepository() throws {
		let base = FileManager.default.temporaryDirectory.appendingPathComponent("disc-" + UUID().uuidString).resolvingSymlinksInPath()
		defer { try? FileManager.default.removeItem(at: base) }
		let root = base.appendingPathComponent("repo")
		try FileManager.default.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
		try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: base)
		XCTAssertNotNil(GitTool.discardTarget("src/a.txt", in: root))
		XCTAssertNotNil(GitTool.discardTarget("link", in: root)) // the link itself may be trashed
		for bad in ["../x", "src/../../x", ".git/config", ".GIT/config", "link/x", ""] { XCTAssertNil(GitTool.discardTarget(bad, in: root), bad) }
	}

	func testIgnoreRulesAreCapped() {
		let text = String(repeating: "a\n", count: GitIgnore.maxRulesPerFile + 500)
		XCTAssertEqual(GitIgnore(text).rules.count, GitIgnore.maxRulesPerFile)
	}
}
