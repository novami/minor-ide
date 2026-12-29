import XCTest
@testable import MinorIDE

final class GitProgressTests: XCTestCase {
	private final class Steps: @unchecked Sendable { var all: [GitProgress.Step] = [] }

	private func steps(_ chunks: [String], isTransfer: Bool = true) -> [GitProgress.Step] {
		let steps = Steps()
		let progress = GitProgress(isTransfer: isTransfer) { steps.all.append($0) }
		for chunk in chunks { progress.read(Data(chunk.utf8)) }
		return steps.all
	}

	/// The words are translated, so only the numbers may matter. A line may come in pieces.
	func testStepsOfATransferMakeOneGrowingNumber() {
		let all = steps(["remote: Počítám objekty: 100% (10/10)\r", "remote: Komprimuji objekty:  50% (1/2)\r", "Přijímám objekty:   0% (0/10)\r",
		                 "Přijímám objekty:  50% (5/1", "0), 1.20 MiB | 3.00 MiB/s\r", "Přijímám objekty: 100% (10/10), 2.40 MiB | 3.00 MiB/s, hotovo.\n",
		                 "Rozkládám rozdíly:  50% (1/2)\r"])
		XCTAssertEqual(all.map(\.percent), [5, 10, 15, 50, 85, 92])
		XCTAssertEqual(all[3].text, "Přijímám objekty: (5/10), 1.20 MiB | 3.00 MiB/s")
	}

	func testARebaseCountsItsCommits() {
		XCTAssertEqual(steps(["Rebasing (1/4)\r", "Rebasing (2/4)\r"], isTransfer: false).map(\.percent), [25, 50])
	}

	func testAFailureKeepsOnlyWhatIsNoProgress() {
		XCTAssertEqual(GitProgress.withoutProgress("Counting: 50% (1/2)\rCounting: 100% (2/2), done.\nfatal: no\n"), "fatal: no\n")
	}

	func testAFetchReportsItsProgress() throws {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		var git = GitTool(path: "/usr/bin/git", environment: ProcessInfo.processInfo.environment)
		let from = folder.appendingPathComponent("from"), to = folder.appendingPathComponent("to")
		for name in ["from", "to"] { XCTAssertEqual(git.run(["init", "-q", name], in: folder)?.status, 0) }
		for number in 0..<20 { try "\(number)".write(to: from.appendingPathComponent("\(number)"), atomically: true, encoding: .utf8) }
		_ = git.run(["add", "."], in: from)
		XCTAssertEqual(git.run(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "x"], in: from)?.status, 0)
		_ = git.run(["remote", "add", "origin", from.path], in: to)
		let steps = Steps()
		git.onProgress = { steps.all.append($0) }
		_ = try git.fetch(in: to).get()
		XCTAssertFalse(steps.all.isEmpty)
		XCTAssertEqual(steps.all.map(\.percent), steps.all.map(\.percent).sorted())
	}
}
