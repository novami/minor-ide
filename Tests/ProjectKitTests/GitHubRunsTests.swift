import XCTest
@testable import MinorIDE

final class GitHubRunsTests: XCTestCase {
	private func run(_ id: Int, _ state: WorkflowRun.State, started: Date = Date()) -> WorkflowRun {
		WorkflowRun(id: id, workflow: "CI", title: "A", branch: "main", commit: "abcdef0123", event: "push", state: state, started: started, updated: nil, attempt: 1, url: nil)
	}

	func testReadsRunsAndJobs() throws {
		let json = #"""
		[{"databaseId":7,"workflowName":"CI","displayTitle":"A","headBranch":"main","headSha":"abc","event":"push","status":"completed","conclusion":"timed_out",
		  "startedAt":"2026-01-01T10:00:00Z","updatedAt":"2026-01-01T10:01:30Z","attempt":2,"url":"https://github.com/o/r/actions/runs/7"},
		 {"databaseId":8,"status":"queued","conclusion":"","startedAt":"0001-01-01T00:00:00Z","url":"javascript:x"}, {"status":"queued"}]
		"""#
		XCTAssertNil(GitHubTool.workflowRuns(Data("{}".utf8)))
		let runs = try XCTUnwrap(GitHubTool.workflowRuns(Data(json.utf8)))
		XCTAssertEqual(runs.map(\.id), [7, 8])
		XCTAssertEqual(runs.map(\.state), [.failed, .waiting])
		XCTAssertEqual(runs.map(\.duration), [90, nil])
		XCTAssertEqual(runs.map(\.attempt), [2, 1])
		XCTAssertEqual(runs.map { $0.url == nil }, [false, true])
		XCTAssertNil(runs[1].started)

		let jobs = try XCTUnwrap(GitHubTool.jobs(Data(#"""
		{"jobs":[{"databaseId":1,"name":"test","status":"in_progress","conclusion":"","startedAt":"2026-01-01T10:00:00Z","completedAt":"0001-01-01T00:00:00Z",
		 "steps":[{"name":"Build","status":"completed","conclusion":"success","startedAt":"2026-01-01T10:00:00Z","completedAt":"2026-01-01T10:00:05Z"}]}]}
		"""#.utf8)))
		XCTAssertEqual(jobs.map(\.state), [.running])
		XCTAssertNil(jobs[0].duration)
		XCTAssertEqual(jobs[0].steps, [.init(name: "Build", state: .passed, duration: 5)])
	}

	func testReadsAnnotations() {
		let found = GitHubTool.annotations(Data(#"""
		[{"path":".github","start_line":3,"annotation_level":"failure","message":"Process completed with exit code 1."},
		 {"path":"app/A.php","start_line":12,"annotation_level":"failure","message":"Undefined variable"},
		 {"path":"app/A.php","start_line":13,"annotation_level":"warning","message":"w"}]
		"""#.utf8))
		XCTAssertEqual(found, [WorkflowAnnotation(message: "Undefined variable", path: "app/A.php", line: 12)])
	}

	func testReadsALog() throws {
		let time = "2026-01-01T10:00:00.1234567Z "
		let text = ["\u{FEFF}" + time + "##[group]Run make", time + "\u{1B}[36;1mecho \"::error::x\"; error: no\u{1B}[0m", time + "##[endgroup]",
		            time + "10 %\r20 %\r", time + "/home/runner/work/shop/shop/src/a.ts:3:5: \u{1B}[31merror: bad\u{1B}[0m", time + "src/a.ts(4,1): warning TS1: error: odd",
		            time + "Found 0 errors.", time + "src/a.ts:3:5: error: bad", time + "##[error]Process completed with exit code 2.", time + "Post job cleanup.", time + "git version"]
			.map { "test\tUNKNOWN STEP\t" + $0 }.joined(separator: "\n") + "\n"
		let log = RunLog(Data(text.utf8), files: RunFiles(["src/a.ts"]))
		XCTAssertEqual(log.lines.map(\.kind), [.heading, .command, .plain, .error, .warning, .plain, .error, .error])
		XCTAssertEqual(log.lines[0].text, "Run make")
		XCTAssertEqual(log.lines[2].text, "20 %")
		// The exit code says nothing when there is a reason.
		XCTAssertEqual(log.errors.map(\.text), ["/home/runner/work/shop/shop/src/a.ts:3:5: error: bad", "src/a.ts:3:5: error: bad"])
		let place = try XCTUnwrap(log.lines[3].places.first)
		XCTAssertEqual(place.path, "src/a.ts")
		XCTAssertEqual(place.line, 3)
		XCTAssertEqual((log.lines[3].text as NSString).substring(with: place.range), "/home/runner/work/shop/shop/src/a.ts:3")

		let short = RunLog(Data(text.utf8), files: RunFiles([]), limit: 2)
		XCTAssertEqual(short.omitted, 6)
		XCTAssertEqual(short.errors.count, 2)
		XCTAssertEqual(RunLog(Data("j\ts\t##[error]Process completed with exit code 2.".utf8), files: RunFiles([])).errors.count, 1)
		// `gh` writes escapes as text.
		let written = RunLog(Data("^[[36;1mmake^[[0m\n^[]8;;https://a.b^Glink^[]8;;^G a^[b\n^[[31mx.ts:1: error: y^[[0m ^".utf8), files: RunFiles([]))
		XCTAssertEqual(written.lines.map(\.text), ["make", "link a^[b", "x.ts:1: error: y ^"])
		XCTAssertEqual(written.lines.map(\.kind), [.command, .plain, .error])
		XCTAssertEqual(RunLog(Data("\u{1B}[".utf8), files: RunFiles([])).lines, [])
	}

	func testTellsErrorsFromTheRest() {
		for text in ["A.swift:1:2: error: x", "TypeError: x", "Error [ERR_X]: y", "--- FAIL: TestA (0.0s)", "Test case 'A.testB()' failed on 'Mac'", " ✗ adds", "[ERROR] Found 3 errors",
		             "PHP Fatal error: x", "a.ts(1,2): error TS2345: x", "npm error code 1", "panic: x"] {
			XCTAssertEqual(RunLog.kind(of: text), .error, text)
		}
		for text in ["Found 0 warnings and 0 errors.", "Test case 'A.testFailedError()' passed on 'Mac'", "error_reporting = E_ALL", "Errors: 0"] {
			XCTAssertEqual(RunLog.kind(of: text), .plain, text)
		}
		XCTAssertEqual(RunLog.kind(of: "warning: not an error: x"), .warning)
	}

	func testFindsFilesOfOtherMachines() {
		let files = RunFiles(["frontend/src/a.ts", "app/Model/User.php", "app/index.php", "www/index.php", "lib/index.js"])
		// A runner, a container and a step in a folder.
		XCTAssertEqual(files.path(of: "/Users/runner/work/shop/shop/app/Model/User.php"), "app/Model/User.php")
		XCTAssertEqual(files.path(of: #"D:\a\_work\shop\shop\app\Model\User.php"#), "app/Model/User.php")
		XCTAssertEqual(files.path(of: "/var/www/html/app/Model/User.php"), "app/Model/User.php")
		XCTAssertEqual(files.path(of: "./src/a.ts"), "frontend/src/a.ts")
		XCTAssertEqual(files.path(of: "User.php"), "app/Model/User.php")
		// More than one, another repository's, outside of it.
		XCTAssertNil(files.path(of: "index.php"))
		XCTAssertNil(files.path(of: "/usr/share/node/index.js"))
		XCTAssertNil(files.path(of: "/home/runner/work/shop/shop/src/a.ts"))
		XCTAssertNil(files.path(of: "../src/a.ts"))
		XCTAssertEqual(files.places(in: "in /app/app/Model/User.php on line 12, User.php:0, v1.2.a").map(\.line), [12, nil])
	}

	func testFollowsRunsOfAPush() {
		let now = Date()
		// Not started yet, then one is through and another may come.
		var next = RunWatch.next([], pushed: now, elapsed: 5)
		XCTAssertNil(next.state)
		XCTAssertTrue(next.goesOn)
		XCTAssertEqual(RunWatch.next([run(1, .passed)], pushed: now, elapsed: 20).state, .running)
		next = RunWatch.next([run(1, .passed), run(2, .skipped)], pushed: now, elapsed: 90)
		XCTAssertEqual(next.state, .passed)
		XCTAssertFalse(next.goesOn)
		// A failure shows at once.
		next = RunWatch.next([run(1, .failed), run(2, .running)], pushed: now, elapsed: 90)
		XCTAssertEqual(next.state, .failed)
		XCTAssertTrue(next.goesOn)
		// Nothing was pushed: the old runs stay out.
		XCTAssertNil(RunWatch.next([run(1, .failed, started: now.addingTimeInterval(-3600))], pushed: now, elapsed: 90).state)
	}

	@MainActor
	func testDetailLeadsFromErrorsToTheLogAndFiles() {
		let job = WorkflowJob(id: 1, name: "test", state: .failed, duration: 5, steps: [.init(name: "Build", state: .failed, duration: 5)])
		let files = RunFiles(["src/a.ts"])
		let log = RunLog(Data("t\ts\tstart\nt\ts\tsrc/a.ts:3:5: error: bad\n".utf8), files: files)
		let annotation = WorkflowAnnotation(message: "Wrong type", path: "src/a.ts", line: 9)
		let detail = RunDetail(jobs: [job], failures: [.init(job: job, annotations: [annotation], log: log)], files: files)
		let made = ActionsText.make(run(1, .failed), detail)
		XCTAssertEqual(made.targets.count, 4)
		XCTAssertEqual(made.targets[0], .file(path: "src/a.ts", line: 9))
		// A workflow that GitHub cannot read has no jobs.
		XCTAssertTrue(ActionsText.make(run(1, .failed), RunDetail()).text.string.contains(Strings.actions.noJobs))
		XCTAssertFalse(ActionsText.make(run(1, .failed), RunDetail(isLoading: true)).text.string.contains(Strings.actions.noJobs))
		guard case .log(let range)? = made.targets.last else { return XCTFail("no jump") }
		XCTAssertEqual((made.text.string as NSString).substring(with: range), "src/a.ts:3:5: error: bad")
	}
}
