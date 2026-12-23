import XCTest
@testable import MinorIDE

final class PHPInlineVariableTests: XCTestCase {
	/// The body of a function after inlining the variable at `^`.
	private func inline(_ body: String, _ others: String = "") throws -> String {
		let head = "<?php\n\(others)function test($a, $b) {\n", foot = "\n}\n"
		var bytes = Array((head + body + foot).utf8)
		let offset = try XCTUnwrap(bytes.firstIndex(of: UInt8(ascii: "^")))
		bytes.remove(at: offset)
		let index = PHPIndex()
		index.update("main.php", source: bytes)
		let plan = try PHPInlineVariable.prepare(at: offset, source: bytes, path: "main.php", index: index) { _ in nil }
		for edit in plan.edits.reversed() { bytes.replaceSubrange(edit.range, with: Array(edit.text.utf8)) }
		XCTAssertTrue(PHPParser.parse(bytes).diagnostics.isEmpty, String(decoding: bytes, as: UTF8.self))
		return String(String(decoding: bytes, as: UTF8.self).dropFirst(head.count).dropLast(foot.count))
	}

	private func refusal(_ body: String, _ others: String = "") -> PHPInlineVariable.Refusal? {
		do {
			XCTFail("inlined: " + (try inline(body, others)))
			return nil
		} catch { return error as? PHPInlineVariable.Refusal }
	}

	func testValues() throws {
		XCTAssertEqual(try inline("\t$^x = 5;\n\techo $x;\n\tfoo($x);"), "\techo 5;\n\tfoo(5);")
		XCTAssertEqual(try inline("\t$x = $a + 1;\n\tif ($b) {\n\t\treturn $^x * 2;\n\t}\n\treturn $x;"),
		               "\tif ($b) {\n\t\treturn ($a + 1) * 2;\n\t}\n\treturn $a + 1;")
		XCTAssertEqual(try inline("\t/** @var int $x */\n\t$^x = $a->load();\n\treturn $x;"), "\treturn $a->load();")
		XCTAssertEqual(try inline("\t$^x = $a->load();\n\t$b = $x;"), "\t$b = $a->load();")
		XCTAssertEqual(try inline("\t$^x = new Foo;\n\t$x->run();"), "\t(new Foo)->run();")
		XCTAssertEqual(try inline("\t$^x = $a + 1;\n\t$a = $x;"), "\t$a = $a + 1;")
		XCTAssertEqual(try inline("\t$^x = load();\n\n\treturn $x;"), "\treturn load();")
		XCTAssertEqual(try inline("\t$^x = 'k'; return $b[$x];"), "\treturn $b['k'];")
		XCTAssertEqual(try inline("\t$^x = [1, 2];\n\tforeach ($x as $y) {}"), "\tforeach ([1, 2] as $y) {}")
	}

	func testChangedOrReferenced() {
		XCTAssertEqual(refusal("$^x = 1; $x = 2; return $x;"), .notOnce)
		XCTAssertEqual(refusal("$^x = 1; $x++; return $x;"), .notOnce)
		XCTAssertEqual(refusal("$^x = []; $x[] = 2; return $x;"), .notOnce)
		XCTAssertEqual(refusal("$^x = 1; [$x, $b] = $a; return $x;"), .notOnce)
		XCTAssertEqual(refusal("$^x = 1; foreach ($a as $x) {} return $x;"), .notOnce)
		XCTAssertEqual(refusal("return $^a;"), .notOnce)
		XCTAssertEqual(refusal("$^x = 1; $y = &$x; return $x;"), .reference)
		XCTAssertEqual(refusal("$^x = $a; sort($x); return $x;"), .reference)
		XCTAssertEqual(refusal("$^x = $a; foreach ($x as &$y) { $y = 1; }"), .reference)
		XCTAssertEqual(refusal("$^x = $a; change($x); return $a;", "function change(&$v) {}\n"), .reference)
		XCTAssertEqual(refusal("$^x = 1; return function () use ($x) { return $x; };"), .reference)
		XCTAssertEqual(refusal("$^x = 1; return \"a $x\";"), .reference)
		XCTAssertEqual(refusal("$^x = 1; return \"a ${x}\";"), .reference)
		XCTAssertEqual(refusal("$^x = 1; return compact('x');"), .reference)
		XCTAssertEqual(refusal("$^x = $a; return fn($a) => $a + $x;"), .reference)
	}

	func testOrder() {
		XCTAssertEqual(refusal("$^x = load(); other(); return $x;"), .order)
		XCTAssertEqual(refusal("$^x = load(); return $x . $x;"), .order)
		XCTAssertEqual(refusal("$^x = load(); return $a && $x;"), .order)
		XCTAssertEqual(refusal("$^x = load(); while ($x) {}"), .order)
		XCTAssertEqual(refusal("$^x = load(); return foo(bar(), $x);"), .order)
		XCTAssertEqual(refusal("$^x = $a; $a = 2; return $x;"), .order)
		XCTAssertEqual(refusal("$^x = $a; return $x + ($a = 5);"), .order)
		XCTAssertEqual(refusal("$^x = $a + 1; change($a); return $x;"), .order)
		XCTAssertEqual(refusal("$r = &$a; $^x = $a; $r = 2; return $x;"), .order)
		XCTAssertEqual(refusal("if ($a) { $^x = 1; } return $x;"), .outside)
		XCTAssertEqual(refusal("while ($a) { echo $x; $^x = 1; }"), .outside)
		XCTAssertEqual(refusal("$^x = 1; return 2;"), .unused)
		XCTAssertEqual(refusal("$^x = /* why */ 1; return $x;"), .comment)
	}
}
