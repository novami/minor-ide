import XCTest
@testable import MinorIDE

final class PHPMoveClassTests: XCTestCase {
	private struct Result {
		var files: [String: String]
		var moves: [String: String]
		var unchanged: Int
		var uncertain: Int
	}

	/// The files after moving the type at `^` in `src/Model/User.php` (or `main`) to `namespace`.
	private func moved(_ main: String, to namespace: String, _ others: [String: String] = [:], mainPath: String = "src/Model/User.php",
	                   autoload: PHPAutoload = PHPAutoload()) throws -> Result {
		var bytes = Array(main.utf8)
		let offset = try XCTUnwrap(bytes.firstIndex(of: UInt8(ascii: "^")))
		bytes.remove(at: offset)
		var all = others.mapValues { Array($0.utf8) }
		all[mainPath] = bytes
		let index = PHPIndex()
		for (path, source) in all { index.update(path, source: source) }
		let move = try PHPMoveClass.prepare(at: offset, source: bytes, path: mainPath, index: index, autoload: autoload,
		                                    files: Array(all.keys)) { all[$0] }
		let plan = try move.plan(to: namespace)
		var texts: [String: String] = [:]
		for (path, edits) in plan.edits {
			var text = all[path] ?? []
			for edit in edits.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
				text.replaceSubrange(Int(edit.range.lowerBound)..<Int(edit.range.upperBound), with: Array(edit.text.utf8))
			}
			texts[path] = String(decoding: text, as: UTF8.self)
		}
		return Result(files: texts, moves: plan.moves, unchanged: plan.unchanged, uncertain: move.uncertain)
	}

	private func assertRefused(_ refusal: PHPMoveClass.Refusal, _ main: String, to namespace: String,
	                           _ others: [String: String] = [:], line: UInt = #line) {
		XCTAssertThrowsError(try moved(main, to: namespace, others), line: line) {
			XCTAssertEqual($0 as? PHPMoveClass.Refusal, refusal, line: line)
		}
	}

	func testImportsNamespaceAndFile() throws {
		let result = try moved("<?php\nnamespace App\\Model;\n\nclass Us^er {}\n", to: "App\\Domain", [
			"src/Controller.php": "<?php\nnamespace App;\n\nuse App\\Model\\User;\n\nnew User;\nnew \\App\\Model\\User;\n",
			"src/Model/Order.php": "<?php\nnamespace App\\Model;\n\nclass Order { function u(): User {} }\n",
			"src/Aliased.php": "<?php\nuse App\\Model\\User as Account;\nnew Account;\n",
		])
		XCTAssertEqual(result.files["src/Model/User.php"], "<?php\nnamespace App\\Domain;\n\nclass User {}\n")
		XCTAssertEqual(result.files["src/Controller.php"],
		               "<?php\nnamespace App;\n\nuse App\\Domain\\User;\n\nnew User;\nnew \\App\\Domain\\User;\n")
		XCTAssertEqual(result.files["src/Model/Order.php"],
		               "<?php\nnamespace App\\Model;\n\nuse App\\Domain\\User;\n\nclass Order { function u(): User {} }\n")
		XCTAssertEqual(result.files["src/Aliased.php"], "<?php\nuse App\\Domain\\User as Account;\nnew Account;\n")
		XCTAssertEqual(result.moves, ["src/Model/User.php": "src/Domain/User.php"])
	}

	func testMovedFileKeepsNamesOfItsOldNamespace() throws {
		let result = try moved("""
		<?php
		declare(strict_types=1);

		namespace App\\Model;

		use Lib\\Base;

		class Us^er extends Base implements Named {
			function make(): Order { return new Sub\\Part(); }
			function self(): static { return new self; }
		}
		""", to: "App\\Domain", [
			"src/Model/Order.php": "<?php\nnamespace App\\Model;\nclass Order {}",
			"src/Model/Named.php": "<?php\nnamespace App\\Model;\ninterface Named {}",
		])
		XCTAssertEqual(result.files["src/Model/User.php"], """
		<?php
		declare(strict_types=1);

		namespace App\\Domain;

		use Lib\\Base;
		use App\\Model\\Named;
		use App\\Model\\Order;

		class User extends Base implements Named {
			function make(): Order { return new \\App\\Model\\Sub\\Part(); }
			function self(): static { return new self; }
		}
		""")
	}

	func testGlobalFileGetsNamespace() throws {
		let result = try moved("<?php\n\nclass Us^er extends Exception {}\n", to: "App", [
			"index.php": "<?php\nnew User;\n",
		], mainPath: "User.php")
		XCTAssertEqual(result.files["User.php"], "<?php\n\nnamespace App;\n\nuse Exception;\n\nclass User extends Exception {}\n")
		XCTAssertEqual(result.files["index.php"], "<?php\n\nuse App\\User;\n\nnew User;\n")
	}

	func testGroupedImport() throws {
		let result = try moved("<?php namespace Lib; class Us^er {}", to: "Core", [
			"a.php": "<?php use Lib\\{User, Post as P};\nnew User; new P;",
			"b.php": "<?php use Lib\\{User};\nnew User;",
		], mainPath: "Lib/User.php")
		XCTAssertEqual(result.files["a.php"], "<?php use Lib\\{Post as P};\nuse Core\\User;\nnew User; new P;")
		XCTAssertEqual(result.files["b.php"], "<?php use Core\\User;\nnew User;")
	}

	func testPSR4DecidesTheFolder() throws {
		let json = #"{"autoload": {"psr-4": {"App\\": "app/"}}}"#
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }
		try json.write(to: dir.appendingPathComponent("composer.json"), atomically: true, encoding: .utf8)
		let autoload = PHPAutoload(root: dir)
		let result = try moved("<?php namespace App\\Model; class Us^er {}", to: "App\\Domain\\Deep", mainPath: "app/Model/User.php",
		                       autoload: autoload)
		XCTAssertEqual(result.moves, ["app/Model/User.php": "app/Domain/Deep/User.php"])
		XCTAssertThrowsError(try moved("<?php namespace App\\Model; class Us^er {}", to: "Other", mainPath: "app/Model/User.php",
		                               autoload: autoload)) {
			XCTAssertEqual($0 as? PHPMoveClass.Refusal, .noFolder)
		}
	}

	func testNEONAndLatteAndStrings() throws {
		let result = try moved("<?php namespace Lib; class Us^er {}", to: "Core", [
			"config.neon": "services:\n\t- Lib\\User\n",
			"s.php": "<?php $x = 'Lib\\\\User';",
		], mainPath: "Lib/User.php")
		XCTAssertEqual(result.files["config.neon"], "services:\n\t- Core\\User\n")
		XCTAssertEqual(result.unchanged, 1)
	}

	func testFunctionsOfTheOldNamespaceAndRelativeNames() throws {
		let result = try moved("<?php\nnamespace App\\Model;\n\nclass Us^er { function f() { return helper(PI) . strlen('x'); } }\n", to: "", [
			"src/helpers.php": "<?php\nnamespace App\\Model;\nfunction helper() {}\nconst PI = 3;\n",
			"src/Other.php": "<?php\nnamespace App;\nuse App\\Model;\nnew Model\\User; new namespace\\Model\\User;\n",
		])
		XCTAssertEqual(result.files["src/Model/User.php"], """
		<?php
		use function App\\Model\\helper;
		use const App\\Model\\PI;

		class User { function f() { return helper(PI) . strlen('x'); } }

		""")
		XCTAssertEqual(result.files["src/Other.php"], "<?php\nnamespace App;\nuse App\\Model;\nnew \\User; new \\User;\n")
		// The folder does not spell the new namespace, so the file stays.
		XCTAssertTrue(result.moves.isEmpty)
	}

	func testSameNamespaceAsTheFileNeedsNoImport() throws {
		let result = try moved("<?php\nnamespace App\\Model;\ninterface Na^med {}\n", to: "App\\Domain", [
			"src/Domain/Impl.php": "<?php\nnamespace App\\Domain;\nuse App\\Model\\Named;\nclass Impl implements Named {}\n",
			"src/Model/Other.php": "<?php\nnamespace App\\Model;\nuse A\\B, App\\Model\\Named;\nclass Other implements Named {}\n",
		], mainPath: "src/Model/Named.php")
		XCTAssertEqual(result.files["src/Domain/Impl.php"],
		               "<?php\nnamespace App\\Domain;\nuse App\\Domain\\Named;\nclass Impl implements Named {}\n")
		XCTAssertEqual(result.files["src/Model/Other.php"],
		               "<?php\nnamespace App\\Model;\nuse A\\B, App\\Domain\\Named;\nclass Other implements Named {}\n")
	}

	func testGroupWithSeveralMembersAndCRLF() throws {
		let result = try moved("<?php namespace Lib; class Us^er {}", to: "Core", [
			"a.php": "<?php\r\nuse Lib\\{Post, User, Tag};\r\nnew User;\r\n",
			"b.php": "<?php\r\nnamespace Lib;\r\n\r\nnew User;\r\n",
		], mainPath: "Lib/User.php")
		XCTAssertEqual(result.files["a.php"], "<?php\r\nuse Lib\\{Post, Tag};\r\nuse Core\\User;\r\nnew User;\r\n")
		XCTAssertEqual(result.files["b.php"], "<?php\r\nnamespace Lib;\r\n\r\nuse Core\\User;\r\n\r\nnew User;\r\n")
	}

	func testDeclareStatementKeepsItsPlace() throws {
		let result = try moved("<?php\ndeclare(strict_types=1);\n\nclass Us^er {}\n", to: "App", mainPath: "User.php")
		XCTAssertEqual(result.files["User.php"], "<?php\ndeclare(strict_types=1);\n\nnamespace App;\n\nclass User {}\n")
	}

	func testMovingToTheGlobalNamespaceDropsTheStatement() throws {
		let result = try moved("<?php\nnamespace App;\n\nclass Us^er extends Base {}\n", to: "\\", [
			"Base.php": "<?php\nnamespace App;\nclass Base {}",
		], mainPath: "User.php")
		XCTAssertEqual(result.files["User.php"], "<?php\nuse App\\Base;\n\nclass User extends Base {}\n")
	}

	func testBracedNamespaceIsRefused() {
		assertRefused(.notAlone, "<?php namespace App { class Us^er {} }", to: "B")
	}

	func testRefusals() {
		assertRefused(.sameNamespace, "<?php namespace App; class Us^er {}", to: "app")
		assertRefused(.invalidNamespace, "<?php namespace App; class Us^er {}", to: "A\\1b")
		assertRefused(.notAlone, "<?php namespace App; class Us^er {} class Other {}", to: "B")
		assertRefused(.taken, "<?php namespace App; class Us^er {}", to: "B", ["b.php": "<?php namespace B; class User {}"])
		assertRefused(.unknown, "<?php namespace App; class User {} func^tion f() {}", to: "B")
	}

	func testMentionsAreOffered() throws {
		let main = "<?php\nnamespace App\\Model;\n\nclass User {}\n", other = "<?php\n// App\\Model\\User\n$a = 'App\\\\Model\\\\User'; $b = 'App\\Model\\UserList'; new \\App\\Model\\User;\n"
		let files = ["src/User.php": Array(main.utf8), "x.php": Array(other.utf8)], index = PHPIndex()
		for (path, source) in files { index.update(path, source: source) }
		let offset = try XCTUnwrap(main.range(of: "User")).lowerBound.utf16Offset(in: main)
		let plan = try PHPMoveClass.prepare(at: offset, source: Array(main.utf8), path: "src/User.php", index: index, autoload: PHPAutoload(), files: Array(files.keys)) { files[$0] }.plan(to: "Lib")
		XCTAssertEqual(plan.possible.map(\.text), ["Lib\\User", "Lib\\\\User"])
		XCTAssertEqual(plan.unchanged, 2)
	}
}
