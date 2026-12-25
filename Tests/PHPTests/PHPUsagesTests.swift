import XCTest
@testable import MinorIDE

final class PHPUsagesTests: XCTestCase {
	/// The lines of usages of the name at `^` in `main`, as `path: text with [name]`.
	private func found(_ main: String, _ others: [String: String] = [:]) -> [String] {
		var bytes = Array(main.utf8)
		guard let offset = bytes.firstIndex(of: UInt8(ascii: "^")) else { return [] }
		bytes.remove(at: offset)
		var files = others.mapValues { Array($0.utf8) }
		files["main.php"] = bytes
		let index = PHPIndex()
		for (path, source) in files { index.update(path, source: source) }
		let usages = PHPUsages.find(at: offset, source: bytes, path: "main.php", index: index,
		                            files: Array(files.keys)) { files[$0] }
		return usages.map { usage in
			var text = files[usage.path] ?? []
			text.insert(UInt8(ascii: "]"), at: Int(usage.range.upperBound))
			text.insert(UInt8(ascii: "["), at: Int(usage.range.lowerBound))
			let start = text[..<Int(usage.range.lowerBound)].lastIndex(of: 10).map { $0 + 1 } ?? 0
			let end = text[start...].firstIndex(of: 10) ?? text.count
			return usage.path + ": " + String(decoding: text[start..<end], as: UTF8.self)
		}
	}

	func testClassesAndAliases() {
		let library = "<?php namespace Lib;\nclass User {}"
		let other = "<?php namespace App;\nuse Lib\\User as Account;\nnew account();\n\\Lib\\USER::class;"
		let unrelated = "<?php namespace App;\nnew User();"
		XCTAssertEqual(found("<?php use Lib\\User;\nnew Us^er;", ["lib.php": library, "other.php": other, "no.php": unrelated]), [
			"lib.php: class [User] {}",
			"main.php: <?php use Lib\\[User];", "main.php: new [User];",
			"other.php: use Lib\\[User] as Account;", "other.php: use Lib\\User as [Account];", "other.php: new [account]();", "other.php: \\Lib\\[USER]::class;",
		])
	}

	func testMembers() {
		let library = "<?php class Base { public $id;\n function save() { $this->save(); $this->id = $id; } }"
		let main = "<?php class User extends Base {}\nfunction f(User $u, $x) { $u->SA^VE(); $x->save(); }"
		XCTAssertEqual(found(main, ["lib.php": library]), [
			"lib.php:  function [save]() { $this->save(); $this->id = $id; } }",
			"lib.php:  function save() { $this->[save](); $this->id = $id; } }",
			"main.php: function f(User $u, $x) { $u->[SAVE](); $x->save(); }",
		])
		XCTAssertEqual(found("<?php function f(Base $b) { $b->i^d; }", ["lib.php": library]), [
			"lib.php: <?php class Base { public $[id];",
			"lib.php:  function save() { $this->save(); $this->[id] = $id; } }",
			"main.php: <?php function f(Base $b) { $b->[id]; }",
		])
	}

	func testLocalVariables() {
		let main = """
		<?php function f($a) {
		function () use ($a) { return fn() => $a^; };
		function () { $a = 1; };
		fn($a) => $a; A::$a; }
		$a = 2;
		"""
		XCTAssertEqual(found(main), [
			"main.php: <?php function f($[a]) {",
			"main.php: function () use ($[a]) { return fn() => $a; };",
			"main.php: function () use ($a) { return fn() => $[a]; };",
		])
		XCTAssertEqual(found("<?php $th^is;"), [])
	}

	/// `$this`, `self` and `parent` in a trait are the classes that use it.
	func testUsagesInTraits() {
		let traits = "<?php trait T { function t() {\n$this->made->go();\nself::$count++;\nstatic::make();\nparent::up();\n} }"
		let user = "class Item { function %go() {} } class P { function %up() {} }\nclass U extends P { use T; private Item $%made; static $%count; private static function %make() {} }"
		func usages(_ name: String, _ others: String = "") -> [String] {
			let main = user.replacingOccurrences(of: "%" + name, with: "^" + name).replacingOccurrences(of: "%", with: "")
			return found("<?php " + main, ["t.php": traits, "v.php": "<?php " + others]).filter { $0.hasPrefix("t.php") }
		}
		XCTAssertEqual(usages("made"), ["t.php: $this->[made]->go();"])
		XCTAssertEqual(usages("count"), ["t.php: self::$[count]++;"])
		XCTAssertEqual(usages("make"), ["t.php: static::[make]();"])
		XCTAssertEqual(usages("up"), ["t.php: parent::[up]();"])
		XCTAssertEqual(usages("go"), ["t.php: $this->made->[go]();"])
		XCTAssertEqual(usages("made", "class V { use T; private $made; }"), ["t.php: $this->[made]->go();"])
		// The parent of the class has nothing to do with what the trait declares.
		XCTAssertEqual(found("<?php class P { function ^log() {} } class U extends P { use T; }", ["t.php": "<?php trait T { function log() {} function t() { $this->log(); } }"]),
		               ["main.php: <?php class P { function [log]() {} } class U extends P { use T; }"])
	}
}
