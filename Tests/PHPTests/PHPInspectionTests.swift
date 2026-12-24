import XCTest
@testable import MinorIDE

final class PHPInspectionTests: XCTestCase {
	/// What is reported about `main`, as `kind name`.
	private func found(_ main: String, library: String = "", unknownNames: Bool = true) -> [String] {
		let index = PHPIndex()
		index.update("lib.php", source: Array(library.utf8))
		let tree = PHPParser.parse(Array(main.utf8))
		XCTAssertEqual(tree.diagnostics, [])
		return PHPInspection.problems(in: tree, path: "main.php", index: index, unknownNames: unknownNames)
			.map { "\($0.kind) \($0.name)" }
	}

	func testUnusedImports() {
		let main = """
		<?php namespace App;
		use Lib\\{Used, Unused, Documented};
		use Lib\\Space;
		use Lib\\Attribute as Marked;
		use Lib\\Method;
		use function Lib\\run, Lib\\stop;
		use const Lib\\LIMIT, Lib\\limit;
		#[marked]
		class A {
			/** @var list<Documented> */
			private $items;
			function method(Used $a) { Space\\call(); $a->method(); RUN(LIMIT); }
		}
		namespace Other;
		use Lib\\Used;
		"""
		XCTAssertEqual(found(main, unknownNames: false), [
			"unusedImport Lib\\Unused", "unusedImport Lib\\Method", "unusedImport Lib\\stop", "unusedImport Lib\\limit",
			"unusedPrivate $items", "unusedImport Lib\\Used",
		])
	}

	func testUnknownNames() {
		let library = "<?php namespace Lib; class User {} function help() {}"
		let main = """
		<?php namespace App;
		use Lib\\User;
		class Own extends User implements Missing {
			use Gone;
			function f(int|Nope $a): static {
				new self; new User(); new Own(); new class {}; new $a;
				Absent::call(); $a instanceof Lost; \\Lib\\help(); Lib();
				isset($a); empty($a); exit(0); local(); lost();
				try {} catch (Failure $e) {}
			}
		}
		function local() {}
		"""
		XCTAssertEqual(found(main, library: library), [
			"unknownClass App\\Missing", "unknownClass App\\Gone", "unknownClass App\\Nope", "unknownClass App\\Absent",
			"unknownClass App\\Lost", "unknownFunction App\\Lib", "unknownFunction App\\lost", "unknownClass App\\Failure",
		])
	}

	func testGuardedNamesAreNotReported() {
		let main = """
		<?php
		if (function_exists('Vendor\\\\fast')) \\Vendor\\fast();
		if (class_exists(Optional::class)) new Optional();
		"""
		XCTAssertEqual(found(main), ["unknownFunction function_exists", "unknownFunction class_exists"])
	}
}
