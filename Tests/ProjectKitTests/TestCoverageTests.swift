import XCTest
@testable import MinorIDE

final class TestCoverageTests: XCTestCase {
	private var root: URL!

	override func setUpWithError() throws {
		root = FileManager.default.temporaryDirectory.appendingPathComponent("coverage-" + UUID().uuidString)
		for path in ["go.mod", "pkg/a.go", "src/A.php"] {
			let url = root.appendingPathComponent(path)
			try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
			try Data((path == "go.mod" ? "module example.com/m\n" : "").utf8).write(to: url)
		}
	}

	override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

	private func key(_ path: String) -> String { root.appendingPathComponent(path).standardizedFileURL.path }

	func testGoModuleInFolder() throws {
		let folder = root.appendingPathComponent("api")
		try FileManager.default.createDirectory(at: folder.appendingPathComponent("p"), withIntermediateDirectories: true)
		try Data("module example.com/api\n".utf8).write(to: folder.appendingPathComponent("go.mod"))
		try Data().write(to: folder.appendingPathComponent("p/b_test.go"))
		let command = ProjectRun.Command(title: "", executable: "go", arguments: [], directory: folder, suite: .go)
		let report = root.appendingPathComponent("report")
		try Data("mode: set\nexample.com/api/p/b_test.go:1.1,2.2 1 1\n".utf8).write(to: report)
		XCTAssertEqual(TestCoverage.files(of: command, report: report, root: root)?.keys.first, key("api/p/b_test.go"))
		try Data("--- FAIL: TestA (0.00s)\n    b_test.go:4: no\nFAIL\texample.com/api/p\t0.1s\n".utf8).write(to: report)
		let failure = try XCTUnwrap(TestReport.failures(of: command, report: report, root: root)?.first)
		XCTAssertEqual(failure.file?.path, root.appendingPathComponent("api/p/b_test.go").path)
		XCTAssertEqual(failure.line, 4)
	}

	func testGoProfile() throws {
		let found = TestCoverage.go("""
		mode: set
		example.com/m/pkg/a.go:4.2,4.11 1 1
		example.com/m/pkg/a.go:4.11,6.3 2 0
		example.com/m/pkg/a.go:7.2,7.14 1 0
		example.com/m/pkg/a.go:7.2,7.14 1 1
		example.com/other/b.go:1.1,2.2 1 1
		example.com/m/../../etc/passwd:1.1,2.2 1 1
		example.com/m/pkg/a.go:9.1,99999999999.2 1 1
		broken
		""", module: root, root: root)
		XCTAssertEqual(Array(found.keys), [key("pkg/a.go")])
		let file = try XCTUnwrap(found.values.first)
		XCTAssertEqual(file.lines, [4: true, 5: false, 6: false, 7: true])
		XCTAssertEqual([file.covered, file.total, file.percent], [2, 4, 50])
	}

	func testCloverOfPHPUnitAndTester() throws {
		let path = root.resolvingSymlinksInPath().appendingPathComponent("src/A.php").path
		let xml = """
		<?xml version="1.0"?><coverage><project><package name="App"><file name="\(path)"><class name="A"/>
		<line num="3" type="method" name="f" count="1"/><line num="4" type="stmt" count="2"/><line num="5" type="stmt" count="0"/>
		<line num="-1" type="stmt" count="1"/></file></package><file name="/etc/hosts"><line num="1" type="stmt" count="1"/></file></project></coverage>
		"""
		let found = TestCoverage.clover(Data(xml.utf8), root: root)
		XCTAssertEqual(Array(found.keys), [key("src/A.php")])
		XCTAssertEqual(found.values.first?.lines, [4: true, 5: false])
		XCTAssertTrue(TestCoverage.clover(Data("<coverage>".utf8), root: root).isEmpty)

		var other = FileCoverage()
		other.lines = [5: true, 6: false]
		let merged = try XCTUnwrap(TestCoverage.merge(found, [key("src/A.php"): other]).values.first)
		XCTAssertEqual(merged.lines, [4: true, 5: true, 6: false])
		XCTAssertEqual([merged.covered, merged.total, merged.percent], [2, 3, 66])
	}

	@MainActor
	func testMarksFollowEdits() {
		let document = TextDocument(text: "a\nb\nc\nd")
		let editor = EditorView(document: document)
		func mark() { document.coverage = [0: true, 1: false, 2: true, 3: false] }
		mark()
		editor.replace(2..<2, with: "x")
		XCTAssertEqual(document.coverage, [0: true, 2: true, 3: false], "the edited line lost its mark")
		editor.undo(nil)
		mark()
		editor.replace(2..<3, with: "b\n1\n2")
		XCTAssertEqual(document.coverage, [0: true, 4: true, 5: false])
		editor.undo(nil)
		mark()
		editor.replace(1..<4, with: "\n")
		XCTAssertEqual(document.coverage, [2: false])
	}
}
