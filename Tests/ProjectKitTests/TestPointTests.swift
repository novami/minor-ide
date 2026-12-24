import XCTest
@testable import MinorIDE

final class TestPointTests: XCTestCase {
	private func points(_ text: String, _ file: String) -> [String] {
		TestPoint.points(in: Array(text.utf8), file: file).map { "\($0.line) \($0.name)\($0.isClass ? " class" : "")" }
	}

	func testGoFunctions() {
		let source = "package a\n\n// func TestNo(t) {}\nfunc TestA(t *testing.T) {\n\tt.Run(\"x\", func(t *testing.T) {})\n}\nfunc TestMain(m *testing.M) {}\nfunc Testing() {}\nfunc TestB(t *testing.T) {}\n"
		XCTAssertEqual(points(source, "a_test.go"), ["3 TestA", "8 TestB"])
		XCTAssertEqual(points(source, "a.go"), [])
	}

	func testPHPMethods() {
		let source = """
		<?php
		namespace App;
		final class UserTest extends \\PHPUnit\\Framework\\TestCase
		{
			public function testName(): void {}
			private function testHelper() {}
			#[Test]
			public function works(): void {}
			/** @test */
			public function documented() {}
			public function provider() {}
		}
		abstract class BaseTest { public function testX() {} }
		class Helper { public function testY() {} }
		"""
		XCTAssertEqual(points(source, "UserTest.php"), ["2 UserTest class", "4 testName", "7 works", "9 documented"])
	}

	func testCounterparts() {
		let files = ["app/Model/User.php", "app/Other/User.php", "tests/Model/UserTest.php", "tests/User.save.phpt", "tests/Test.php", "a/x.go", "a/x_test.go", "b/x_test.go"]
		XCTAssertEqual(TestPoint.counterparts(of: "app/Model/User.php", among: files), ["tests/Model/UserTest.php", "tests/User.save.phpt"])
		XCTAssertEqual(TestPoint.counterparts(of: "tests/Model/UserTest.php", among: files), ["app/Model/User.php", "app/Other/User.php"])
		XCTAssertEqual(TestPoint.counterparts(of: "a/x.go", among: files), ["a/x_test.go"])
		XCTAssertEqual(TestPoint.counterparts(of: "a/x_test.go", among: files), ["a/x.go"])
		XCTAssertEqual(TestPoint.counterparts(of: "readme.md", among: files), [])
	}

	@MainActor func testMarksFollowEdits() async throws {
		let document = TextDocument(text: "package a\nfunc TestA(t *testing.T) {}\n")
		document.testFinder = { TestPoint.points(in: $0, file: "a_test.go") }
		for _ in 0..<300 where document.testPoints.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
		XCTAssertEqual(document.testPoints.map(\.line), [1])
	}
}
