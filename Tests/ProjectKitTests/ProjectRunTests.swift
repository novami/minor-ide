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
			["test", "./...", "-coverprofile=/tmp/c.xml"], ["--coverage-clover", "/tmp/c.xml"],
			["--coverage", "/tmp/c.xml", "--coverage-src", root.appendingPathComponent("src").path, "-C", "tests"],
		])
		XCTAssertEqual(measured.map(\.variables), [[], ["XDEBUG_MODE"], ["XDEBUG_MODE"]])
		// The report of failures is written as well.
		XCTAssertEqual(measured[1].reporting(to: report).arguments.first, "--log-junit")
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
