import XCTest
@testable import MinorIDE

final class TestReportTests: XCTestCase {
	private var root: URL!

	override func setUpWithError() throws {
		root = FileManager.default.temporaryDirectory.appendingPathComponent("report-" + UUID().uuidString)
		for path in ["go.mod", "p_test.go", "pkg/a_test.go", "bad/b.go", "tests/UserTest.php", "tests/user.phpt"] {
			let url = root.appendingPathComponent(path)
			try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
			try Data((path == "go.mod" ? "module example.com/m\n" : "").utf8).write(to: url)
		}
	}

	override func tearDownWithError() throws {
		try FileManager.default.removeItem(at: root)
	}

	private func place(_ failure: TestFailure) -> String {
		guard let file = failure.file, let line = failure.line else { return "" }
		return String(file.path.dropFirst(root.path.count + 1)) + ":\(line)"
	}

	func testGoOutput() {
		let output = """
		# example.com/m/bad [example.com/m/bad.test]
		bad/b.go:2:11: undefined: x
		panic: printed by a passing test
		ok  \texample.com/m/fine\t0.1s
		--- FAIL: TestP (0.00s)
		panic: assignment to entry in nil map [recovered]

		goroutine 34 [running]:
		testing.tRunner.func1()
		\t/opt/go/src/testing/testing.go:2128 +0x2c8
		example.com/m.TestP(0x1?)
		\t\(root.resolvingSymlinksInPath().path)/p_test.go:3 +0x2c
		FAIL\texample.com/m\t0.335s
		FAIL\texample.com/m/bad [build failed]
		noise
		--- FAIL: TestA (0.00s)
		    a_test.go:3: log line
		    a_test.go:4: got 1
		        second
		--- FAIL: TestB (0.00s)
		    --- FAIL: TestB/sub_x (0.00s)
		        a_test.go:5: boom
		FAIL
		FAIL\texample.com/m/pkg\t0.332s
		FAIL
		""".replacingOccurrences(of: "\n", with: "\r\n")
		let failures = TestReport.go(output, directory: root, root: root)
		XCTAssertEqual(failures.map(\.name), ["bad/b.go", "TestP", "TestA", "TestB/sub_x"])
		XCTAssertEqual(failures.map(place), ["bad/b.go:2", "p_test.go:3", "pkg/a_test.go:4", "pkg/a_test.go:5"])
		XCTAssertEqual(failures[2].message, "log line\ngot 1\nsecond")
	}

	func testPHPUnitReport() throws {
		let file = root.resolvingSymlinksInPath().appendingPathComponent("tests/UserTest.php").path
		let xml = """
		<testsuites><testsuite name="s">
		<testcase name="testOk" class="App\\UserTest" file="\(file)" line="5"/>
		<testcase name="testName" class="App\\UserTest" file="\(file)" line="10"><failure type="x">App\\UserTest::testName
		Failed asserting that false is true.

		/elsewhere/Assert.php:3
		\(file):12</failure></testcase>
		</testsuite></testsuites>
		"""
		let failures = try XCTUnwrap(TestReport.junit(Data(xml.utf8), directory: root, root: root))
		XCTAssertEqual(failures.map(\.name), ["UserTest::testName"])
		XCTAssertEqual(failures.map(place), ["tests/UserTest.php:12"])
		XCTAssertTrue(failures[0].message.hasPrefix("Failed asserting"))
		XCTAssertNil(TestReport.junit(Data("<testsuites>".utf8), directory: root, root: root))
	}

	func testTesterReport() throws {
		let xml = """
		<testsuites><testsuite>
		<testcase classname="tests/user.phpt dataset=1" name="tests/user.phpt dataset=1">
		<failure message="Failed: 1 should be 2
		in project/tests/user.phpt(7) Tester\\Assert::same(2, 1)"/>
		</testcase>
		</testsuite></testsuites>
		"""
		let failures = try XCTUnwrap(TestReport.junit(Data(xml.utf8), directory: root, root: root))
		XCTAssertEqual(failures.map(place), ["tests/user.phpt:7"])
		XCTAssertEqual(failures.first?.message, "Failed: 1 should be 2")
	}
}
