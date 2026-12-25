import XCTest
@testable import MinorIDE

final class PHPRenameTests: XCTestCase {
	private struct Result {
		var files: [String: String]
		var moves: [String: String]
		var uncertain: Int
	}

	/// The files after renaming the name at `^` in `main.php` to `new`.
	private func renamed(_ main: String, to new: String, _ others: [String: String] = [:],
	                     outside: [String: String] = [:]) throws -> Result {
		var bytes = Array(main.utf8)
		let offset = try XCTUnwrap(bytes.firstIndex(of: UInt8(ascii: "^")))
		bytes.remove(at: offset)
		var files = others.mapValues { Array($0.utf8) }
		files["main.php"] = bytes
		let all = files.merging(outside.mapValues { Array($0.utf8) }) { own, _ in own }
		let index = PHPIndex()
		for (path, source) in all { index.update(path, source: source) }
		let rename = try PHPRename.prepare(at: offset, source: bytes, path: "main.php", index: index,
		                                   files: Array(files.keys)) { all[$0] }
		let plan = try rename.plan(to: new)
		var texts: [String: String] = [:]
		for (path, ranges) in plan.edits {
			var text = files[path] ?? []
			for range in ranges.reversed() {
				text.replaceSubrange(Int(range.lowerBound)..<Int(range.upperBound), with: Array(plan.name.utf8))
			}
			texts[path] = String(decoding: text, as: UTF8.self)
		}
		return Result(files: texts, moves: plan.moves, uncertain: rename.uncertain)
	}

	private func assertRefused(_ refusal: PHPRename.Refusal, _ main: String, to new: String,
	                           _ others: [String: String] = [:], outside: [String: String] = [:],
	                           line: UInt = #line) {
		XCTAssertThrowsError(try renamed(main, to: new, others, outside: outside), line: line) {
			XCTAssertEqual($0 as? PHPRename.Refusal, refusal, line: line)
		}
	}

	func testClassWithAliasAndFile() throws {
		let result = try renamed("<?php use Lib\\User;\nnew Us^er;", to: "Person", [
			"lib/User.php": "<?php namespace Lib;\nclass User {}",
			"other.php": "<?php use Lib\\User as Account;\nnew Account;",
		])
		XCTAssertEqual(result.files, [
			"main.php": "<?php use Lib\\Person;\nnew Person;",
			"lib/User.php": "<?php namespace Lib;\nclass Person {}",
			"other.php": "<?php use Lib\\Person as Account;\nnew Account;",
		])
		XCTAssertEqual(result.moves, ["lib/User.php": "lib/Person.php"])
	}

	func testMethodAcrossHierarchy() throws {
		let result = try renamed("<?php function f(Child $c, $x) { $c->sa^ve(); $x->save(); }", to: "store", [
			"types.php": """
			<?php interface Saves { function save(); }
			class Base implements Saves { function save() {} }
			class Child extends Base { function save() { parent::save(); } }
			class Other { function save() {} }
			$a = new class implements Saves { function save() {} };
			""",
		])
		XCTAssertEqual(result.files["types.php"], """
		<?php interface Saves { function store(); }
		class Base implements Saves { function store() {} }
		class Child extends Base { function store() { parent::store(); } }
		class Other { function save() {} }
		$a = new class implements Saves { function store() {} };
		""")
		XCTAssertEqual(result.files["main.php"], "<?php function f(Child $c, $x) { $c->store(); $x->save(); }")
		XCTAssertEqual(result.uncertain, 1)
	}

	func testPromotedPropertyAndLocals() throws {
		let main = "<?php class A { function __construct(private $i^d) { echo $id; } function get() { return $this->id; } }"
		XCTAssertEqual(try renamed(main, to: "$key").files["main.php"],
		               "<?php class A { function __construct(private $key) { echo $key; } function get() { return $this->key; } }")
		let local = try renamed("<?php function f($a) { return $^a; }\nf(a: 1); $a = 2;", to: "b")
		XCTAssertEqual(local.files["main.php"], "<?php function f($b) { return $b; }\nf(a: 1); $a = 2;")
		XCTAssertEqual(local.uncertain, 1)
		let text = "<?php $^a = 1; echo \"$a {$a}[0] $a->b\", <<<END\n$a\nEND;"
		XCTAssertEqual(try renamed(text, to: "z").files["main.php"], text.replacingOccurrences(of: "^", with: "")
			.replacingOccurrences(of: "$a", with: "$z"))
	}

	func testRefusals() {
		assertRefused(.outsideProject, "<?php new Th^ing;", to: "Other", outside: ["vendor.php": "<?php class Thing {}"])
		assertRefused(.outsideProject, "<?php class A implements I { function ru^n() {} }", to: "go",
		              outside: ["vendor.php": "<?php interface I { function run(); }"])
		assertRefused(.reserved, "<?php class A { function __constr^uct() {} }", to: "make")
		assertRefused(.invalidName, "<?php class A^ {}", to: "List")
		assertRefused(.taken, "<?php class A^ {} class B {}", to: "b")
		assertRefused(.taken, "<?php class A { function a^() {} } class C extends A { function b() {} }", to: "B")
		assertRefused(.taken, "<?php function f() { $^a = 1; $b = 2; }", to: "b")
		assertRefused(.unknown, "<?php $x->noth^ing();", to: "other")
	}

	/// A trait calls what its class declares. With several classes only a name that means one declaration changes.
	func testMembersUsedByTraits() throws {
		let shared = "<?php trait T { function t() { $this->made->go(); } }", user = "<?php class U { use T; private Item $ma^de; }"
		XCTAssertEqual(try renamed(user, to: "item", ["t.php": shared]).files["t.php"], "<?php trait T { function t() { $this->item->go(); } }")
		let two = try renamed(user, to: "item", ["t.php": shared, "v.php": "<?php class V { use T; private $made; }"])
		XCTAssertNil(two.files["t.php"])
		XCTAssertEqual(two.uncertain, 1)
		// Inherited by one of the classes.
		XCTAssertEqual(try renamed(user, to: "item", ["t.php": shared, "v.php": "<?php class P { protected $made; } class V extends P { use T; }"]).uncertain, 1)
		// From the trait all of them change.
		let all = try renamed("<?php trait T { function t() { $this->ma^de; } }", to: "item", ["u.php": "<?php class U { use T; private $made; }", "v.php": "<?php class V { use T; private $made; }"])
		XCTAssertEqual(all.files, ["main.php": "<?php trait T { function t() { $this->item; } }", "u.php": "<?php class U { use T; private $item; }", "v.php": "<?php class V { use T; private $item; }"])
		XCTAssertEqual(all.uncertain, 0)
	}

	/// The class behind a property differs with the class that uses the trait.
	func testChainsInTraits() throws {
		let shared = "<?php trait T { function t() { $this->made->go(); } }", item = "<?php class Item { function g^o() {} } class U { use T; private Item $made; }"
		XCTAssertEqual(try renamed(item, to: "run", ["t.php": shared]).files["t.php"], "<?php trait T { function t() { $this->made->run(); } }")
		let two = try renamed(item, to: "run", ["t.php": shared, "v.php": "<?php class Other { function go() {} } class V { use T; private Other $made; }"])
		XCTAssertNil(two.files["t.php"])
		XCTAssertEqual(two.uncertain, 1)
		// More classes than are looked at leave it unknown.
		let many = "<?php " + (0..<60).map { "class V\($0) { use T; }" }.joined(separator: " ")
		let result = try renamed(item, to: "run", ["t.php": shared, "v.php": many])
		XCTAssertNil(result.files["t.php"])
		XCTAssertEqual(result.uncertain, 1)
	}
}
