import XCTest
@testable import MinorIDE

final class PHPSafeDeleteTests: XCTestCase {
	/// What is found about the declaration at `^` in `main.php`, and the file without it.
	private func delete(_ main: String, _ others: [String: String] = [:]) throws -> (plan: PHPSafeDelete, text: String) {
		var bytes = Array(main.utf8)
		let offset = try XCTUnwrap(bytes.firstIndex(of: UInt8(ascii: "^")))
		bytes.remove(at: offset)
		var all = others.mapValues { Array($0.utf8) }
		all["main.php"] = bytes
		let index = PHPIndex()
		for (path, source) in all where path.hasSuffix(".php") { index.update(path, source: source) }
		let plan = try PHPSafeDelete.prepare(at: offset, source: bytes, path: "main.php", index: index, files: Array(all.keys)) { all[$0] }
		bytes.removeSubrange(plan.range)
		return (plan, String(decoding: bytes, as: UTF8.self))
	}

	func testUnusedMethod() throws {
		let (plan, text) = try delete("<?php\nclass A\n{\n\tpublic $x;\n\n\t/** Doc. */\n\t#[Pure]\n\tpublic function l^oad() { $this->load(); }\n\n\tfunction b() {}\n}\n")
		XCTAssertEqual(text, "<?php\nclass A\n{\n\tpublic $x;\n\n\tfunction b() {}\n}\n")
		XCTAssertEqual(plan.usages, [])
		XCTAssertEqual(plan.possible, [])
		XCTAssertFalse(plan.isWholeFile)
		XCTAssertTrue(plan.isImplicit) // the attribute
	}

	func testUsagesAndDoubts() throws {
		let (plan, _) = try delete("<?php\nclass A { function lo^ad() {} }\n", [
			"sure.php": "<?php\nfunction t(A $a) { $a->load(); }\n",
			"unknown.php": "<?php\nfunction t2($a) { $a->load(); }\n",
			"string.php": "<?php\nfoo([$x, 'load'], 'A::load', 'load more');\n",
			"config.neon": "services:\n\t- Foo\n\t\tsetup:\n\t\t\t- load()\n",
			"other.php": "<?php\nclass B { function load() {} }\nfunction t3(B $b) { $b->load(); }\n",
		])
		XCTAssertEqual(plan.usages.map(\.path), ["sure.php"])
		XCTAssertEqual(plan.possible.map(\.path), ["config.neon", "string.php", "string.php", "unknown.php"])
		XCTAssertFalse(plan.isImplicit)
	}

	func testOverridden() throws {
		let (plan, _) = try delete("<?php\nclass A implements I { function lo^ad() {} }\n",
		                           ["I.php": "<?php\ninterface I { function load(); }\nfunction t(I $i) { $i->load(); }\n"])
		XCTAssertEqual(plan.usages, [])
		XCTAssertEqual(plan.possible.map(\.path), ["I.php", "I.php"])
	}

	func testPrivateAndDynamic() throws {
		let unknown = ["u.php": "<?php\nfunction t($a) { $a->load(); }\n"]
		XCTAssertEqual(try delete("<?php\nclass A { private function lo^ad() {} }\n", unknown).plan.possible, [])
		XCTAssertEqual(try delete("<?php\nclass A { private function lo^ad() {} function x($n) { $this->$n(); } }\n").plan.possible.count, 1)
		XCTAssertTrue(try delete("<?php\nclass A { function action^List() {} }\n").plan.isImplicit)
	}

	func testTypes() throws {
		let (plan, _) = try delete("<?php\ndeclare(strict_types=1);\nnamespace App;\nuse X\\Y;\n\nfinal class Fo^o extends Y {}\n",
		                           ["use.php": "<?php\nuse App\\Foo;\nnew Foo;\n", "c.neon": "a: App\\Foo\n"])
		XCTAssertTrue(plan.isWholeFile)
		XCTAssertEqual(plan.usages.map(\.path), ["c.neon", "use.php", "use.php"])
		XCTAssertFalse(try delete("<?php\nclass Fo^o {}\nrun();\n").plan.isWholeFile)
	}

	func testPropertiesAndConstants() throws {
		XCTAssertEqual(try delete("<?php\nclass A { public $a, $^b, $c; }\n").text, "<?php\nclass A { public $a, $c; }\n")
		XCTAssertEqual(try delete("<?php\nclass A { const X = 1, ^Y = 2; }\n").text, "<?php\nclass A { const X = 1; }\n")
		XCTAssertEqual(try delete("<?php\nenum A\n{\n\tcase X;\n\tcase ^Y;\n}\n").text, "<?php\nenum A\n{\n\tcase X;\n}\n")
		let (plan, text) = try delete("<?php\nclass A\n{\n\tprivate int $^b = 1;\n\n\tfunction c() { return $this->b; }\n}\n")
		XCTAssertEqual(text, "<?php\nclass A\n{\n\tfunction c() { return $this->b; }\n}\n")
		XCTAssertEqual(plan.usages.count, 1)
	}

	func testRefusals() {
		XCTAssertThrowsError(try delete("<?php\nclass A { function __construct(private int $^a) {} }\n")) {
			XCTAssertEqual($0 as? PHPSafeDelete.Refusal, .promoted)
		}
		XCTAssertThrowsError(try delete("<?php\nfunction a() {}\n^a();\n")) {
			XCTAssertEqual($0 as? PHPSafeDelete.Refusal, .unknown)
		}
	}

	func testPrivateMemberUsedByATrait() throws {
		let (plan, _) = try delete("<?php\nclass U { use T; private function lo^ad() {} }\n", ["t.php": "<?php\ntrait T { function t() { $this->load(); } }\n"])
		XCTAssertEqual(plan.usages.map(\.path), ["t.php"])
	}
}
