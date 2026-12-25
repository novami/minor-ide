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
		git = GitTool(path: GitTool.testPath, environment: [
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

	/// Add to Git takes only new files, of a folder all of them, and no other change.
	func testAddsOnlyUntrackedFiles() throws {
		try FileManager.default.createDirectory(at: root.appendingPathComponent("lib/deep"), withIntermediateDirectories: true)
		try write("lib/old.txt", "a")
		_ = try git.stage(["lib/old.txt"], in: root).get()
		XCTAssertEqual(git.run(["commit", "-q", "-m", "x"], in: root)?.status, 0)
		try write("lib/old.txt", "b")
		for path in ["lib/new.txt", "lib/deep/[a].txt", "library.txt"] { try write(path, "x") }
		let kinds = Dictionary(uniqueKeysWithValues: try changes().map { ($0.path, $0.kind) })
		XCTAssertEqual(GitChange.untracked(at: "lib/old.txt", in: kinds), [])
		XCTAssertEqual(GitChange.untracked(at: "library.txt", in: kinds), ["library.txt"])
		let found = GitChange.untracked(at: "lib", in: kinds)
		XCTAssertEqual(found, ["lib/deep/[a].txt", "lib/new.txt"])
		_ = try git.stage(found, in: root).get()
		let after = Dictionary(uniqueKeysWithValues: try changes().map { ($0.path, $0) })
		XCTAssertEqual(after["lib/new.txt"]?.kind, .added)
		XCTAssertEqual(after["lib/deep/[a].txt"]?.kind, .added)
		XCTAssertEqual(after["lib/old.txt"]?.staging, GitChange.Staging.none)
		XCTAssertEqual(after["library.txt"]?.kind, .untracked)
	}

	func testIgnoredFilesAndFolders() throws {
		try FileManager.default.createDirectory(at: root.appendingPathComponent("lib/deep"), withIntermediateDirectories: true)
		for path in ["lib/deep/a.txt", "x.log", "kept.log", "b.txt"] { try write(path, "x") }
		_ = try git.stage(["kept.log"], in: root).get()
		try write(".gitignore", "lib/\n*.log\n")
		let status = try git.status(in: root, withIgnored: true).get()
		XCTAssertEqual(status.ignored, ["lib", "x.log"])
		XCTAssertTrue(git.ignores("x.log", in: root))
		XCTAssertFalse(git.ignores("other.txt", in: root))
		XCTAssertEqual(Set(status.changes.map(\.path)), ["kept.log", ".gitignore", "b.txt"])
		XCTAssertTrue(try git.status(in: root).get().ignored.isEmpty)
	}

	private func discard(_ change: GitChange) throws {
		try git.discard(change, in: root, trash: { try FileManager.default.removeItem(at: $0) }).get()
	}

	func testPartialStage() throws {
		let base = (1...30).map { "line \($0)" }
		func text(_ lines: [String]) -> String { lines.joined(separator: "\n") + "\n" }
		try write("h.txt", text(base))
		_ = try git.stage(["h.txt"], in: root).get()
		_ = try git.commit(message: "base", amend: false, in: root).get()
		var edited = base
		edited[1] = "first"
		edited.insert("added", at: 15)
		edited[28] = "last"
		try write("h.txt", text(edited))
		func current() throws -> (GitChange, PartialStage) {
			let change = try XCTUnwrap(changes().first)
			return (change, try XCTUnwrap(git.partialStage(of: change, in: root)))
		}
		func toggle(_ index: Int) throws {
			let (change, stage) = try current()
			_ = try git.toggle(stage.regions[index], of: change, in: root).get()
		}

		XCTAssertEqual(try current().1.regions.map(\.state), [.none, .none, .none])
		try toggle(1)
		var middle = base
		middle.insert("added", at: 15)
		XCTAssertEqual(git.contents(path: "h.txt", at: "", in: root), Data(text(middle).utf8))
		try toggle(2)
		XCTAssertEqual(try current().1.regions.map(\.state), [.none, .full, .full])
		// A staged line edited again is only partly in the commit.
		edited[28] = "later"
		try write("h.txt", text(edited))
		XCTAssertEqual(try current().1.regions.map(\.state), [.none, .full, .partial])
		try toggle(0)
		XCTAssertEqual(try current().1.regions.map(\.state), [.full, .full, .partial])
		try toggle(2)
		XCTAssertEqual(try changes().map(\.staging), [.full])
		for index in 0..<3 { try toggle(index) }
		XCTAssertEqual(try changes().map(\.staging), [.none])
		XCTAssertEqual(read("h.txt"), text(edited))
	}

	func testChosenLines() throws {
		func text(_ lines: [String]) -> Data { Data((lines.joined(separator: "\n") + "\n").utf8) }
		let base = text(["a", "b", "c", "}", "y", "z"])
		let working = text(["a", "b2", "c2", "}", "y", "new", "more", "z"])
		try base.write(to: root.appendingPathComponent("l.txt"))
		_ = try git.stage(["l.txt"], in: root).get()
		_ = try git.commit(message: "base", amend: false, in: root).get()
		try working.write(to: root.appendingPathComponent("l.txt"))
		func choose(_ region: Int, _ lines: PartialStage.Lines) throws -> PartialStage {
			let change = try XCTUnwrap(changes().first)
			let stage = try XCTUnwrap(git.partialStage(of: change, in: root))
			_ = try git.choose(lines, of: stage.regions[region], of: change, in: root).get()
			return try XCTUnwrap(git.partialStage(of: try XCTUnwrap(changes().first), in: root))
		}
		// One replaced line alone keeps its place.
		let first = PartialStage.Lines(removed: [1], added: [1])
		var stage = try choose(0, first)
		XCTAssertEqual(git.contents(path: "l.txt", at: "", in: root), text(["a", "b2", "c", "}", "y", "z"]))
		XCTAssertEqual(stage.regions[0].state, .partial)
		XCTAssertEqual(stage.chosenLines(stage.regions[0]), first)
		stage = try choose(0, .init(removed: [2], added: []))
		XCTAssertEqual(git.contents(path: "l.txt", at: "", in: root), text(["a", "b", "}", "y", "z"]))
		// All of them is the file on disk, none the committed one.
		stage = try choose(0, stage.changedLines(stage.regions[0]))
		XCTAssertEqual(stage.regions.map(\.state), [.full, .none])
		stage = try choose(1, stage.changedLines(stage.regions[1]))
		XCTAssertEqual(try changes().map(\.staging), [.full])
		_ = try choose(1, .init())
		_ = try choose(0, .init())
		XCTAssertEqual(try changes().map(\.staging), [.none])
	}

	func testChosenLinesWithoutLineBreakAndWithForeignText() throws {
		func stage(_ base: String, _ index: String, _ working: String) -> PartialStage {
			PartialStage(base: Data(base.utf8), index: Data(index.utf8), working: Data(working.utf8))
		}
		var file = stage("a\nb", "a\nb", "a\nb2\nc")
		XCTAssertEqual(String(decoding: file.choosing(.init(removed: [], added: [2]), in: file.regions[0]), as: UTF8.self), "a\nb\nc")
		file = stage("a\nb", "a\nb\nc", "a\nb2\nc")
		XCTAssertEqual(file.chosenLines(file.regions[0]), .init(removed: [], added: [2]))
		// A line edited again after it went into the commit.
		file = stage("a\nb\nc\n", "a\nx\nc\n", "a\ny\nd\n")
		XCTAssertNil(file.chosenLines(file.regions[0]))
		// The committed and the added line are the same, the click decides which one it is.
		file = stage("x\ny\n", "x\n", "1\nx2\nx\n")
		for region in file.regions {
			let all = file.changedLines(region)
			for line in all.added {
				let one = PartialStage.Lines(removed: all.removed, added: [line])
				let next = stage("x\ny\n", String(decoding: file.choosing(one, in: region), as: UTF8.self), "1\nx2\nx\n")
				for after in next.regions where after.base == region.base && after.working == region.working {
					XCTAssertEqual(next.chosenLines(after, known: one), one)
				}
			}
		}
	}

	func testPartialStageOfANewFile() throws {
		try write("n.txt", "a\nb")
		var change = try XCTUnwrap(changes().first)
		var stage = try XCTUnwrap(git.partialStage(of: change, in: root))
		_ = try git.toggle(try XCTUnwrap(stage.regions.first), of: change, in: root).get()
		XCTAssertEqual(try changes().map(\.kind), [.added])
		change = try XCTUnwrap(changes().first)
		stage = try XCTUnwrap(git.partialStage(of: change, in: root))
		_ = try git.toggle(try XCTUnwrap(stage.regions.first), of: change, in: root).get()
		XCTAssertEqual(try changes().map(\.kind), [.untracked])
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

	func testBranchesAndSync() throws {
		try write("a.txt", "one\n")
		_ = try git.stage(["a.txt"], in: root).get()
		_ = try git.commit(message: "first", amend: false, in: root).get()
		let server = root.appendingPathComponent(".git/server.git")
		XCTAssertEqual(git.run(["init", "-q", "--bare", server.path], in: root)?.status, 0)
		XCTAssertEqual(git.run(["remote", "add", "origin", server.path], in: root)?.status, 0)

		_ = try git.createBranch("topic", in: root).get()
		_ = try git.push(publish: ("origin", "topic"), in: root).get()
		var status = try git.status(in: root).get()
		XCTAssertEqual(status.upstream, "origin/topic")
		try write("a.txt", "two\n")
		_ = try git.stage(["a.txt"], in: root).get()
		_ = try git.commit(message: "second", amend: false, in: root).get()
		status = try git.status(in: root).get()
		XCTAssertEqual([status.ahead, status.behind], [1, 0])
		_ = try git.push(in: root).get()
		_ = try git.push("topic", to: "origin", branch: "review/topic", setUpstream: false, in: root).get()
		XCTAssertTrue(git.branches(in: root).remote.contains("origin/review/topic"))
		XCTAssertEqual(try git.status(in: root).get().upstream, "origin/topic")
		XCTAssertEqual(git.run(["push", "-q", "origin", ":review/topic"], in: root)?.status, 0)
		XCTAssertEqual(git.run(["reset", "-q", "--hard", "HEAD~1"], in: root)?.status, 0)
		_ = try git.fetch(in: root).get()
		XCTAssertEqual(try git.status(in: root).get().behind, 1)
		_ = try git.pull(in: root).get()
		XCTAssertEqual(read("a.txt"), "two\n")

		_ = try git.switchBranch("main", in: root).get()
		XCTAssertEqual(git.run(["branch", "-q", "-D", "topic"], in: root)?.status, 0)
		XCTAssertEqual(git.branches(in: root).local, ["main"])
		XCTAssertEqual(git.branches(in: root).remote, ["origin/topic"])
		_ = try git.trackBranch("origin/topic", in: root).get()
		XCTAssertEqual(git.branches(in: root).local, ["main", "topic"])
		XCTAssertEqual(git.branches(in: root).remote, [])
		XCTAssertThrowsError(try git.createBranch("-f", in: root).get())
	}

	func testPullOfADivergedBranchLeavesTheChoice() throws {
		func commit(_ file: String) throws {
			try write(file, file)
			_ = try git.stage([file], in: root).get()
			_ = try git.commit(message: file, amend: false, in: root).get()
		}
		func run(_ arguments: String...) { XCTAssertEqual(git.run(arguments, in: root)?.status, 0) }
		func history() -> [String] { git.lines(["log", "--format=%s"], in: root) }
		try commit("base")
		let server = root.appendingPathComponent(".git/server.git")
		run("init", "-q", "--bare", server.path)
		run("remote", "add", "origin", server.path)
		try commit("theirs")
		_ = try git.push(publish: ("origin", "main"), in: root).get()
		run("reset", "-q", "--hard", "HEAD~1")
		XCTAssertNil(try git.pull(in: root).get()) // moved forward
		run("reset", "-q", "--hard", "HEAD~1")
		try commit("ours")
		XCTAssertEqual(try git.pull(in: root).get(), GitTool.Divergence(ahead: 1, behind: 1))
		XCTAssertEqual(history(), ["ours", "base"])

		_ = try git.integrateUpstream(.rebase, in: root).get()
		XCTAssertEqual(history(), ["ours", "theirs", "base"])
		run("reset", "-q", "--hard", "ORIG_HEAD")
		_ = try git.integrateUpstream(.merge, in: root).get()
		XCTAssertEqual(Set(history().dropFirst()), ["ours", "theirs", "base"])
		XCTAssertEqual(git.syncCounts(in: root)?.behind, 0)

		// A remote out of reach is a failure, whatever was fetched before.
		run("reset", "-q", "--hard", "HEAD~1")
		run("remote", "set-url", "origin", server.path + "-gone")
		XCTAssertThrowsError(try git.pull(in: root).get())
	}

	func testPullAndRenameOfAnotherBranch() throws {
		func commit(_ text: String) throws {
			try write("a.txt", text)
			_ = try git.stage(["a.txt"], in: root).get()
			_ = try git.commit(message: "c", amend: false, in: root).get()
		}
		func head(_ name: String) -> String? {
			git.run(["rev-parse", name], in: root).map { String(decoding: $0.stdout, as: UTF8.self) }
		}
		try commit("one\n")
		let server = root.appendingPathComponent(".git/server.git")
		XCTAssertEqual(git.run(["init", "-q", "--bare", server.path], in: root)?.status, 0)
		XCTAssertEqual(git.run(["remote", "add", "origin", server.path], in: root)?.status, 0)
		_ = try git.createBranch("topic", in: root).get()
		try commit("two\n")
		_ = try git.push(publish: ("origin", "topic"), in: root).get()
		let pushed = head("topic")
		XCTAssertEqual(git.run(["reset", "-q", "--hard", "HEAD~1"], in: root)?.status, 0)
		_ = try git.switchBranch("main", in: root).get()
		XCTAssertEqual(git.branches(in: root).tracking, ["topic"])

		_ = try git.renameBranch("topic", to: "feature/new", in: root).get()
		XCTAssertEqual(git.branches(in: root).local, ["feature/new", "main"])
		XCTAssertThrowsError(try git.renameBranch("feature/new", to: "main", in: root).get())

		// Still follows origin/topic. The checked-out branch and files stay.
		_ = try git.pullBranch("feature/new", in: root).get()
		XCTAssertEqual(head("feature/new"), pushed)
		XCTAssertEqual(read("a.txt"), "one\n")
		XCTAssertThrowsError(try git.pullBranch("main", in: root).get())
		// Diverged: nothing is overwritten.
		_ = try git.switchBranch("feature/new", in: root).get()
		XCTAssertEqual(git.run(["reset", "-q", "--hard", "HEAD~1"], in: root)?.status, 0)
		try commit("other\n")
		let own = head("feature/new")
		_ = try git.switchBranch("main", in: root).get()
		XCTAssertThrowsError(try git.pullBranch("feature/new", in: root).get())
		XCTAssertEqual(head("feature/new"), own)
	}

	func testMergeAndDeleteBranch() throws {
		func commit(_ file: String, _ text: String) throws {
			try write(file, text)
			_ = try git.stage([file], in: root).get()
			_ = try git.commit(message: file, amend: false, in: root).get()
		}
		try commit("a.txt", "one\n")
		_ = try git.createBranch("topic", in: root).get()
		try commit("b.txt", "topic\n")
		_ = try git.switchBranch("main", in: root).get()
		XCTAssertEqual(try git.deleteBranch("topic", in: root).get()?.onlyHere, 1)
		XCTAssertEqual(git.branches(in: root).local, ["main", "topic"])
		_ = try git.merge("topic", in: root).get()
		XCTAssertEqual(read("b.txt"), "topic\n")
		_ = try git.deleteBranch("topic", in: root).get()
		XCTAssertEqual(git.branches(in: root).local, ["main"])

		// Unmerged commits go only when confirmed, and only those the user saw.
		_ = try git.createBranch("squashed", in: root).get()
		try commit("c.txt", "c\n")
		_ = try git.switchBranch("main", in: root).get()
		let unmerged = try XCTUnwrap(git.deleteBranch("squashed", in: root).get())
		XCTAssertThrowsError(try git.deleteUnmergedBranch("squashed", at: "0000", in: root).get())
		_ = try git.deleteUnmergedBranch("squashed", at: unmerged.commit, in: root).get()
		XCTAssertEqual(git.branches(in: root).local, ["main"])
		XCTAssertThrowsError(try git.deleteBranch("main", in: root).get()) // checked out

		// A conflict stays open until it is aborted.
		_ = try git.createBranch("one", in: root).get()
		try commit("a.txt", "from one\n")
		_ = try git.switchBranch("main", in: root).get()
		try commit("a.txt", "from main\n")
		XCTAssertThrowsError(try git.merge("one", in: root).get())
		XCTAssertEqual(try changes().first?.kind, .conflicted)
		// Staged with its markers, or with only some of them deleted, it is not committed.
		func commitMerge() throws -> [String] {
			_ = try git.stage(["a.txt"], in: root).get()
			return try git.withoutConflicts(in: root) { git.commit(message: "merge", amend: false, in: root) }.get()
		}
		XCTAssertEqual(try commitMerge(), ["a.txt"])
		try write("a.txt", "<<<<<<< HEAD\r\nfrom main\r\n")
		XCTAssertEqual(try commitMerge(), ["a.txt"])
		_ = try git.abortMerge(in: root).get()
		XCTAssertEqual(read("a.txt"), "from main\n")
		XCTAssertTrue(try changes().isEmpty)
		XCTAssertThrowsError(try git.merge("one", in: root).get())
		try write("a.txt", "both\n=======\n")
		XCTAssertEqual(try commitMerge(), [])
		XCTAssertTrue(try changes().isEmpty)
	}

	func testHistoryAndBlame() throws {
		func commit(_ text: String, _ message: String) throws {
			try write("a.txt", text)
			_ = try git.stage(["a.txt"], in: root).get()
			_ = try git.commit(message: message, amend: false, in: root).get()
		}
		try commit("one\n", "first")
		try commit("one\ntwo\n", "second")
		try write("a.txt", "one\ntwo\nthree\n")
		let log = try git.log(path: "a.txt", in: root).get()
		XCTAssertEqual(log.map(\.subject), ["second", "first"])
		XCTAssertEqual(log[0].author, "t")
		XCTAssertTrue(try git.show(log[0].hash, in: root).get().contains("+two"))
		XCTAssertThrowsError(try git.show("--output=x", in: root).get())

		let blame = try git.blame(path: "a.txt", in: root).get()
		XCTAssertEqual(blame.map(\.text), ["one", "two", "three"])
		XCTAssertEqual(blame.prefix(2).map(\.summary), ["first", "second"])
		XCTAssertEqual(blame.map(\.isCommitted), [true, true, false])

		// CRLF is one `Character` in Swift.
		try commit("one\r\ntwo\r\n", "third")
		XCTAssertEqual(try git.blame(path: "a.txt", in: root).get().map(\.text), ["one", "two"])
	}

	/// Blame goes back through the commits of a line, also under the name the file had then.
	func testBlameOfEarlierVersions() throws {
		func commit(_ name: String, _ text: String, _ message: String) throws {
			try write(name, text)
			_ = try git.stage([name], in: root).get()
			_ = try git.commit(message: message, amend: false, in: root).get()
		}
		let old = "ž \"q\" \\ x.txt"
		try commit(old, "one\ntwo\nthree\n", "first")
		_ = try git.checked(["mv", old, "new.txt"], in: root).get()
		try commit("new.txt", "one\n2\nthree\n", "second")
		let blame = try git.blame(path: "new.txt", in: root).get()
		XCTAssertNil(blame[0].previous)
		let previous = try XCTUnwrap(blame[1].previous)
		XCTAssertEqual(previous.path, old)
		XCTAssertEqual(try git.blame(path: previous.path, revision: previous.hash, in: root).get().map(\.text), ["one", "two", "three"])

		let log = try git.log(path: "new.txt", in: root).get()
		XCTAssertEqual(log.map { git.path(of: "new.txt", in: $0.hash, root: root) }, ["new.txt", old])
		XCTAssertNil(git.path(of: "new.txt", in: "--all", root: root))
		XCTAssertTrue(try git.showFile(log[1].hash, path: "new.txt", in: root).get().contains("+two"))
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

	func testRemotesAreAddedEditedAndRemoved() throws {
		_ = try git.addRemote("backup", address: "git@example.invalid:team/app.git", in: root).get()
		XCTAssertEqual(git.remoteList(in: root), [GitRemote(name: "backup", address: "git@example.invalid:team/app.git")])
		_ = try git.renameRemote("backup", to: "mirror", in: root).get()
		_ = try git.setRemoteAddress("git@example.invalid:team/new.git", of: "mirror", in: root).get()
		XCTAssertEqual(git.remoteList(in: root), [GitRemote(name: "mirror", address: "git@example.invalid:team/new.git")])
		XCTAssertEqual(git.remoteAddresses(in: root), ["git@example.invalid:team/new.git"])
		_ = try XCTUnwrap(git.run(["remote", "set-url", "--push", "mirror", "git@push.example.invalid:team/new.git"], in: root))
		XCTAssertEqual(git.remoteAddresses(in: root), ["git@example.invalid:team/new.git", "git@push.example.invalid:team/new.git"])
		_ = try git.removeRemote("mirror", in: root).get()
		XCTAssertEqual(git.remoteList(in: root), [])
		XCTAssertEqual(GitAddress.withoutSecret("https://me:token@example.invalid/a.git"), "https://example.invalid/a.git")
		XCTAssertEqual(GitAddress.withoutSecret("ssh://git@example.invalid/a.git"), "ssh://git@example.invalid/a.git")
	}

	func testRemoteIsReachedAndItsFaviconFound() throws {
		try write("a.txt", "one\n")
		_ = try git.reachRemote(root.path, in: root).get()
		XCTAssertThrowsError(try git.reachRemote(root.path + "/missing", in: root).get())
		XCTAssertEqual(Favicon.url(for: "git@github.com:team/app.git")?.absoluteString, "https://github.com/favicon.ico")
		XCTAssertEqual(Favicon.url(for: "ssh://git@git.example.invalid:2222/a.git")?.absoluteString,
		               "https://git.example.invalid/favicon.ico")
		XCTAssertNil(Favicon.url(for: "work:team/app.git"))
		XCTAssertNil(Favicon.image(Data("<svg/>".utf8)))
	}

	func testStashPushListApplyAndDrop() throws {
		try write("a.txt", "one\n")
		try git.stage(["a.txt"], in: root).get()
		try git.commit(message: "first", amend: false, in: root).get()
		try write("a.txt", "two\n")
		try write("new.txt", "x\n")
		try git.stashPush(message: "my work", includeUntracked: true, in: root).get()
		XCTAssertEqual(read("a.txt"), "one\n")
		XCTAssertNil(read("new.txt"))
		let list = git.stashList(in: root)
		XCTAssertEqual(list.map(\.ref), ["stash@{0}"])
		XCTAssertTrue(list[0].message.hasSuffix("my work"))
		// The user's Git may color its output and use an external diff.
		for (key, value) in [("color.ui", "always"), ("diff.external", "false")] {
			XCTAssertEqual(git.run(["config", key, value], in: root)?.status, 0)
		}
		XCTAssertTrue(String(decoding: try git.stashPatch("stash@{0}", in: root).get(), as: UTF8.self).contains("\n+two\n"))
		try git.stash(.apply, "stash@{0}", in: root).get()
		XCTAssertEqual(read("a.txt"), "two\n")
		XCTAssertFalse(GitTool.isStashRef("--all"))
		XCTAssertFalse(GitTool.isStashRef("stash@{-1}"))
		XCTAssertTrue(GitTool.isStashRef("stash@{12}"))
		try git.stash(.drop, "stash@{0}", in: root).get()
		XCTAssertTrue(git.stashList(in: root).isEmpty)
	}

	func testCherryPickTakesCommitsMissingHere() throws {
		try write("a.txt", "one\n")
		try git.stage(["a.txt"], in: root).get()
		try git.commit(message: "first", amend: false, in: root).get()
		XCTAssertEqual(git.run(["switch", "-q", "-c", "other"], in: root)?.status, 0)
		try write("b.txt", "b\n")
		try git.stage(["b.txt"], in: root).get()
		try git.commit(message: "add b", amend: false, in: root).get()
		XCTAssertEqual(git.run(["switch", "-q", "main"], in: root)?.status, 0)
		// A new second gives the picked copy another hash, as in real use.
		Thread.sleep(forTimeInterval: 1.1)
		let missing = try git.missingCommits(from: "other", in: root).get()
		XCTAssertEqual(missing.map(\.subject), ["add b"])
		try git.cherryPick(missing.map(\.hash), in: root).get()
		XCTAssertEqual(read("b.txt"), "b\n")
		XCTAssertTrue(try git.missingCommits(from: "other", in: root).get().isEmpty)
		XCTAssertThrowsError(try git.cherryPick(["--abort"], in: root).get())
	}

	func testRebaseOntoAnotherBranchAndAbortAConflict() throws {
		try write("a.txt", "one\n")
		try git.stage(["a.txt"], in: root).get()
		try git.commit(message: "first", amend: false, in: root).get()
		XCTAssertEqual(git.run(["switch", "-q", "-c", "feature"], in: root)?.status, 0)
		try write("f.txt", "f\n")
		try git.stage(["f.txt"], in: root).get()
		try git.commit(message: "feature", amend: false, in: root).get()
		XCTAssertEqual(git.run(["switch", "-q", "main"], in: root)?.status, 0)
		try write("m.txt", "m\n")
		try git.stage(["m.txt"], in: root).get()
		try git.commit(message: "main", amend: false, in: root).get()
		XCTAssertEqual(git.run(["switch", "-q", "feature"], in: root)?.status, 0)
		try git.rebase(onto: "main", in: root).get()
		XCTAssertNotNil(read("m.txt"))
		XCTAssertNotNil(read("f.txt"))
		// A conflict leaves the rebase open until it is aborted.
		XCTAssertEqual(git.run(["switch", "-q", "main"], in: root)?.status, 0)
		try write("a.txt", "main\n")
		try git.stage(["a.txt"], in: root).get()
		try git.commit(message: "main a", amend: false, in: root).get()
		XCTAssertEqual(git.run(["switch", "-q", "feature"], in: root)?.status, 0)
		try write("a.txt", "feature\n")
		try git.stage(["a.txt"], in: root).get()
		try git.commit(message: "feature a", amend: false, in: root).get()
		XCTAssertThrowsError(try git.rebase(onto: "main", in: root).get())
		XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".git/rebase-merge").path))
		try git.rebase(.abort, in: root).get()
		XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".git/rebase-merge").path))
		XCTAssertEqual(read("a.txt"), "feature\n")
	}

	func testKindOfANewFile() throws {
		try write("n [1].txt", "a\n")
		try write("i.log", "a\n")
		try write(".gitignore", "*.log\n")
		func kind(_ name: String) -> GitChange.Kind? { git.newFileKind(of: root.appendingPathComponent(name)) }
		XCTAssertEqual(kind("n [1].txt"), .untracked)
		XCTAssertNil(kind("i.log"))
		_ = try git.stage(["n [1].txt"], in: root).get()
		XCTAssertEqual(kind("n [1].txt"), .added)
	}

	func testCommittedVersionOnAServer() throws {
		for (index, text) in ["one\n", "two\n", "three\n"].enumerated() {
			try write("š a.txt", text)
			if index == 1 { try write("b.txt", "b\n") }
			try git.stage(["."], in: root).get()
			try git.commit(message: text, amend: false, in: root).get()
		}
		XCTAssertEqual(git.committedContents(path: "š a.txt", sum: PosixChecksum.sum(Data("one\n".utf8)), in: root), Data("one\n".utf8))
		XCTAssertEqual(git.committedContents(path: "š a.txt", sum: PosixChecksum.sum(Data("three\n".utf8)), in: root), Data("three\n".utf8))
		// The same length, but changed on the server.
		XCTAssertNil(git.committedContents(path: "š a.txt", sum: PosixChecksum.sum(Data("onE\n".utf8)), in: root))
		XCTAssertNil(git.committedContents(path: "none", sum: PosixChecksum.sum(Data("one\n".utf8)), in: root))
		let log = try git.log(in: root).get()
		XCTAssertEqual(git.changedFiles(in: log[1].hash, root: root), ["b.txt", "š a.txt"])
		XCTAssertEqual(git.changedFiles(in: log[2].hash, root: root), ["š a.txt"])
	}
}

final class GitBranchNameTests: XCTestCase {
	func testSanitized() {
		XCTAssertEqual(GitBranchName.sanitized("  Úprava (příliš) žlutého _- kůňě!\n"), "Uprava-prilis-zluteho-kune")
		XCTAssertEqual(GitBranchName.sanitized("/feature//-x..y.lock"), "feature/x.y")
		XCTAssertEqual(GitBranchName.sanitized("fix -", final: false), "fix-")
		XCTAssertEqual(GitBranchName.chosen("úprava#1", suggested: "úprava#1"), "úprava#1")
		XCTAssertEqual(GitBranchName.chosen("úprava 2", suggested: "úprava"), "uprava-2")
		XCTAssertFalse(GitBranchName.isPaste(from: "fix", to: "fix-"))
		XCTAssertTrue(GitBranchName.isPaste(from: "", to: "fix - "))
		XCTAssertTrue(GitBranchName.isPaste(from: "main", to: "fix-"))
	}
}

final class GitFolderChangesTests: XCTestCase {
	func testFolders() {
		let folders = GitFolderChanges.folders(of: [
			"readme.md": .untracked, "app/a.php": .modified, "app/Model/b.php": .added, "app/Model/c.php": .added,
			"old/d.php": .deleted, "nested/": .untracked, "www/e.php": .conflicted, "www/f.php": .modified,
		])
		XCTAssertEqual(Set(folders.keys), ["", "app", "app/Model", "old", "nested", "www"])
		XCTAssertEqual(folders["app"]?.counts, [.modified: 1, .added: 2])
		XCTAssertEqual(folders["app"]?.kind, .modified)
		XCTAssertEqual(folders["app/Model"], GitFolderChanges(.added, .added))
		XCTAssertEqual(folders["app/Model"]?.kind, .added)
		XCTAssertEqual(folders["old"]?.kind, .deleted)
		XCTAssertEqual(folders["www"]?.kind, .conflicted)
		XCTAssertEqual(folders[""]?.counts.values.reduce(0, +), 8)
	}
}
