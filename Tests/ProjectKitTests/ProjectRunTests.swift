import XCTest
@testable import MinorIDE

final class ProjectRunTests: XCTestCase {
	private var root: URL!

	override func setUpWithError() throws {
		root = FileManager.default.temporaryDirectory.appendingPathComponent("run-" + UUID().uuidString)
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
	}

	override func tearDownWithError() throws {
		try FileManager.default.removeItem(at: root)
	}

	private func write(_ path: String, _ text: String = "", executable: Bool = false) throws {
		let url = root.appendingPathComponent(path)
		try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
		try Data(text.utf8).write(to: url)
		if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
	}

	private func commands(_ request: ProjectRun.Request) throws -> [ProjectRun.Command] {
		try ProjectRun.commands(request, root: root, which: { "/bin/" + $0 }).get()
	}

	func testAllTestsOfEveryKind() throws {
		XCTAssertFalse(ProjectRun.canTest(root))
		try write("go.mod")
		try write("tests/a.phpt")
		try write("vendor/bin/tester", executable: true)
		// Installed without a configuration beside Tester: not the project's test runner.
		try write("vendor/bin/phpunit", executable: true)
		XCTAssertEqual(try commands(.tests).map(\.title), ["go test", "Nette Tester"])
		try write("phpunit.xml.dist")
		XCTAssertEqual(try commands(.tests).map(\.title), ["go test", "PHPUnit", "Nette Tester"])
		XCTAssertEqual(try commands(.tests)[1].arguments, [])
	}

	func testGoModulesInFolders() throws {
		try write("vendor/x/go.mod")
		try write("a/b/c/d/go.mod")
		XCTAssertFalse(ProjectRun.canTest(root))
		try write("backend/go.mod")
		try write("backend/tools/go.mod")
		try write("services/api/go.mod")
		let found = try commands(.tests)
		XCTAssertEqual(found.map(\.title), ["go test backend", "go test services/api"])
		XCTAssertEqual(found.map(\.directory.lastPathComponent), ["backend", "api"])
		XCTAssertEqual(GoModules.base(of: root.appendingPathComponent("backend/pkg/x"), root: root).lastPathComponent, "backend")
		XCTAssertEqual(GoModules.base(of: root.appendingPathComponent("services"), root: root), root)
		// One in the root stands for the whole project.
		try write("go.mod")
		XCTAssertEqual(try commands(.tests).map(\.title), ["go test"])
		// With the modules its workspace names.
		try Data("go 1.27\n\nuse ./services/api // one\nuse (\n\t.\n\t./backend/tools\n\t../out\n\t./missing\n)\nreplace x => ./backend\n".utf8)
			.write(to: root.appendingPathComponent("go.work"))
		XCTAssertEqual(try commands(.tests).map(\.title), ["go test", "go test backend/tools", "go test services/api"])
	}

	func testCoverageAddsTheOptionsOfEachTool() throws {
		try write("go.mod")
		try write("src/a.php")
		try write("tests/a.phpt")
		try write("phpunit.xml")
		for tool in ["phpunit", "tester"] { try write("vendor/bin/" + tool, executable: true) }
		let report = URL(fileURLWithPath: "/tmp/c.xml")
		let commands = try commands(.coverage)
		XCTAssertTrue(commands.allSatisfy(\.measuresCoverage))
		XCTAssertFalse(try self.commands(.tests).contains(where: \.measuresCoverage))
		let measured = commands.map { $0.measuring(to: report) }
		XCTAssertEqual(measured.map(\.arguments), [
			["test", "./...", "-coverprofile=/tmp/c.xml"], ["--coverage-clover", "/tmp/c.xml", "--coverage-filter", root.appendingPathComponent("src").path],
			["--coverage", "/tmp/c.xml", "--coverage-src", root.appendingPathComponent("src").path, "-C", "tests"],
		])
		XCTAssertEqual(measured.map(\.variables), [[], ["XDEBUG_MODE"], ["XDEBUG_MODE"]])
		// Its own list of sources wins, one in a comment does not count.
		for (text, count) in [("<!-- <include> --><phpunit/>", 4), ("<source><include>\n<file>a.php</file></include></source>", 2)] {
			try Data(text.utf8).write(to: root.appendingPathComponent("phpunit.xml"))
			XCTAssertEqual(commands[1].measuring(to: report).arguments.count, count, text)
		}
		// The report of failures is written as well.
		XCTAssertEqual(measured[1].reporting(to: report).arguments.first, "--log-junit")
	}

	func testOneTest() throws {
		try write("vendor/bin/tester", executable: true)
		let php = root.appendingPathComponent("tests/UserTest.php"), go = root.appendingPathComponent("pkg/a_test.go")
		XCTAssertEqual(try commands(.test(php, name: "testName")).first?.arguments, [php.path, "--method=testName"])
		XCTAssertNil(try commands(.test(php, name: "testName")).first?.suite)
		try write("vendor/bin/phpunit", executable: true)
		XCTAssertEqual(try commands(.test(php, name: "testName")).first?.arguments,
		               ["--filter", "/::testName( with data set .*)?$/", php.path])
		XCTAssertEqual(try commands(.test(go, name: "TestA")).first?.arguments, ["test", "-run", "^TestA$", "."])
		XCTAssertThrowsError(try commands(.test(php, name: "a|b")))
	}

	func testRunsFailedTestsOnly() throws {
		func failure(_ name: String, _ file: String?) -> TestFailure {
			TestFailure(name: name, message: "", file: file.map(root.appendingPathComponent), line: 1)
		}
		func run(_ suite: ProjectRun.Suite, _ arguments: [String]) -> ProjectRun.Command {
			ProjectRun.Command(title: "t", executable: "x", arguments: arguments, directory: root, suite: suite)
		}
		let go = run(.go, ["test", "./..."])
		XCTAssertEqual(go.rerunning([failure("TestB", "pkg/b_test.go"), failure("TestA/sub", "a_test.go")]).arguments,
		               ["test", "-run", "^(TestA|TestB)$", ".", "./pkg"])
		XCTAssertEqual(go.rerunning([failure("TestA", nil)]).arguments, ["test", "-run", "^TestA$", "./..."])
		XCTAssertEqual(go.rerunning([failure("pkg/b.go", "pkg/b.go")]), go)
		XCTAssertEqual(run(.phpunit, ["tests"]).rerunning([failure(#"ATest::testB with data set "x/y""#, nil), failure("ATest::testA", nil)]).arguments,
		               ["--filter", #"/\b(ATest::testA|ATest::testB with data set "x\/y")$/"#, "tests"])
		XCTAssertEqual(run(.tester, ["-C", "tests"]).rerunning([failure("a", "tests/a.phpt"), failure("a b", "tests/a.phpt")]).arguments,
		               ["-C", root.appendingPathComponent("tests/a.phpt").path])
	}

	func testTestsOfOneFile() throws {
		try write("vendor/bin/tester", executable: true)
		let php = root.appendingPathComponent("tests/UserTest.php")
		XCTAssertEqual(try commands(.testFile(php)).first?.arguments, ["-C", php.path])
		try write("vendor/bin/phpunit", executable: true)
		XCTAssertEqual(try commands(.testFile(php)).first?.arguments, [php.path])
		XCTAssertEqual(try commands(.testFile(root.appendingPathComponent("a.phpt"))).first?.title, "Nette Tester a.phpt")
		let go = try commands(.testFile(root.appendingPathComponent("pkg/a_test.go")))
		XCTAssertEqual(go.first?.arguments, ["test", "."])
		XCTAssertEqual(go.first?.directory.lastPathComponent, "pkg")
		XCTAssertFalse(ProjectRun.canTest(file: root.appendingPathComponent("User.php"), root: root))
	}

	func testReportingKeepsTheTestCommand() throws {
		try write("go.mod")
		try write("tests/a.phpt")
		try write("vendor/bin/tester", executable: true)
		let report = root.appendingPathComponent("report")
		let commands = try commands(.tests).map { $0.reporting(to: report) }
		XCTAssertEqual(commands[0].executable, "/bin/bash")
		XCTAssertEqual(commands[0].arguments.suffix(4), [report.path, "/bin/go", "test", "./..."])
		XCTAssertEqual(commands[1].arguments, ["-o", "console", "-o", "junit:" + report.path, "-C", "tests"])
	}

	func testRunFileAndMissingTool() {
		let file = root.appendingPathComponent("-x.php")
		let result = ProjectRun.commands(.file(file), root: root, which: { _ in nil })
		XCTAssertEqual(result, .failure(.notFound("php")))
		XCTAssertEqual(try commands(.file(file)).first?.arguments, [file.path])
		XCTAssertFalse(ProjectRun.canRun(root.appendingPathComponent("a_test.go")))
	}

	func testComposerScripts() throws {
		try write("composer.json", #"{"scripts": {"test": "x", "post-install-cmd": "y", "--evil": "z", "cs": ["a"]}}"#)
		XCTAssertEqual(ProjectRun.composerScripts(root), ["cs", "test"])
		XCTAssertEqual(try commands(.composerScript("cs")).first?.arguments, ["run-script", "cs"])
		XCTAssertEqual(try commands(.composerRequire("a/b")).first?.arguments, ["require", "--dev", "a/b"])
		XCTAssertThrowsError(try commands(.composerScript("--evil")))
	}
}
