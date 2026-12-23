import XCTest
@testable import MinorIDE

final class PHPInlineMethodTests: XCTestCase {
	/// The files after inlining the function at `^` of the first one, and the plan.
	private func inline(files: [String], onlyThis: Bool = false) throws -> (texts: [String], plan: PHPInlineMethod.Plan) {
		var bytes = files.map { Array($0.utf8) }
		let offset = try XCTUnwrap(bytes[0].firstIndex(of: UInt8(ascii: "^")))
		bytes[0].remove(at: offset)
		let index = PHPIndex(), names = files.indices.map { "\($0).php" }
		for (name, text) in zip(names, bytes) { index.update(name, source: text) }
		let sources = Dictionary(uniqueKeysWithValues: zip(names, bytes))
		let found = try PHPInlineMethod.prepare(at: offset, source: bytes[0], path: names[0], index: index, files: names) { sources[$0] }
		let plan = try found.plan(onlyThis: onlyThis)
		for (at, name) in names.enumerated() {
			for edit in (plan.edits[name] ?? []).reversed() {
				bytes[at].replaceSubrange(Int(edit.range.lowerBound)..<Int(edit.range.upperBound), with: Array(edit.text.utf8))
			}
			XCTAssertTrue(PHPParser.parse(bytes[at]).diagnostics.isEmpty, String(decoding: bytes[at], as: UTF8.self))
		}
		return (bytes.map { String(decoding: $0, as: UTF8.self) }, plan)
	}

	/// The body of `test` after inlining the method `x` of the same class, which is gone then.
	private func body(_ method: String, _ code: String, stays: Bool = false) throws -> String {
		let head = "<?php\nclass A {\n\tfunction test($a, $b) {\n\t\t", foot = "\n\t}\n"
		let (texts, plan) = try inline(files: [head + code + foot + "\n\tprivate function ^x" + method + "\n}\n"])
		XCTAssertEqual(plan.removesDeclaration, !stays, texts[0])
		XCTAssertTrue(texts[0].hasPrefix(head), texts[0])
		if !stays { XCTAssertTrue(texts[0].hasSuffix(foot + "}\n"), texts[0]) }
		return String(texts[0].dropFirst(head.count)).components(separatedBy: "\n\t}\n")[0]
	}

	private func refusal(_ method: String, _ code: String) -> PHPInlineMethod.Refusal? {
		do {
			XCTFail("inlined: " + (try body(method, code)))
			return nil
		} catch { return error as? PHPInlineMethod.Refusal }
	}

	func testValues() throws {
		XCTAssertEqual(try body("($n) { return $n + 1; }", "return $this->x($a) * 2;"), "return ($a + 1) * 2;")
		XCTAssertEqual(try body("($n, $m = 5) { return $n * $m; }", "return $this->x($a + 1);"), "return ($a + 1) * 5;")
		XCTAssertEqual(try body("($n, $m = 5) { return [$n, $m]; }", "return $this->x(m: $b, n: 1);"), "return [1, $b];")
		XCTAssertEqual(try body("($n) { return $this->db->find($n); }", "return $this->x($this->id)?->name;"),
		               "return $this->db->find($this->id)?->name;")
		// The call could change `db`, so it still runs first.
		XCTAssertEqual(try body("($n) { return $this->db->find($n); }", "return $this->x($this->id());"),
		               "$n = $this->id();\n\t\treturn $this->db->find($n);")
		XCTAssertEqual(try body("($n) { return $n . '!'; }", "return $this->x($this->x('a'));"), "return ('a' . '!') . '!';")
		XCTAssertEqual(try body("() { return new B; }", "$this->x()->run();"), "(new B)->run();")
		XCTAssertEqual(try body("($l) { return array_map(fn($a) => $a * 2, $l); }", "return $this->x($b);"),
		               "return array_map(fn($a) => $a * 2, $b);")
	}

	func testStatements() throws {
		let log = "($t) {\n\t\t// note\n\t\t$line = trim($t);\n\n\t\t$this->out($line);\n\t}"
		XCTAssertEqual(try body(log, "$this->x($a);\n\t\treturn 1;"),
		               "// note\n\t\t$line = trim($a);\n\n\t\t$this->out($line);\n\t\treturn 1;")
		XCTAssertEqual(try body(log, "if ($b) {\n\t\t\t$this->x($a);\n\t\t}"),
		               "if ($b) {\n\t\t\t// note\n\t\t\t$line = trim($a);\n\n\t\t\t$this->out($line);\n\t\t}")
		// A name the caller has already.
		XCTAssertEqual(try body("($t) { $b = f($t); g($b); }", "$this->x($a); return $b;"), "$b2 = f($a); g($b2); return $b;")
		// The returned variable becomes the assigned one.
		XCTAssertEqual(try body("($t) {\n\t\t$r = [];\n\t\t$r[] = $t;\n\t\treturn $r;\n\t}", "$all = $this->x($a);\n\t\treturn $all;"),
		               "$all = [];\n\t\t$all[] = $a;\n\t\treturn $all;")
		XCTAssertEqual(try body("($t) {\n\t\t$t++;\n\t\treturn $t;\n\t}", "return $this->x($a);"), "$t = $a;\n\t\t$t++;\n\t\treturn $t;")
		XCTAssertEqual(try body("($t) { return $t . $t; }", "return $this->x(load());"), "$t = load();\n\t\treturn $t . $t;")
		XCTAssertEqual(try body("() {}", "$this->x();\n\t\treturn 1;"), "return 1;")
		XCTAssertEqual(try body("($t) { $s = '\n'; f($s, $t); }", "$this->x(1);"), "$s = '\n'; f($s, 1);")
	}

	func testPropertiesDoNotChangeTheirObject() throws {
		XCTAssertEqual(try body("($o, $v) { $this->n++; $this->list[] = $v; $o->v = $v; }", "$this->x($a, $b);"),
		               "$this->n++; $this->list[] = $b; $a->v = $b;")
		XCTAssertEqual(try body("($v) { return $this->n * $v; }", "return $this->x(++$this->n);"), "$v = ++$this->n;\n\t\treturn $this->n * $v;")
		XCTAssertEqual(try body("($o) { $o['v'] = 1; return $o; }", "return $this->x($a);"), "$o = $a;\n\t\t$o['v'] = 1;\n\t\treturn $o;")
	}

	func testClosuresAndStrings() throws {
		XCTAssertEqual(try body("($k) { return fn($v) => $v[$k]; }", "return $this->x($a);"), "$k = $a;\n\t\treturn fn($v) => $v[$k];")
		XCTAssertEqual(try body("($k) { return \"a $k\"; }", "return $this->x($a);"), "return \"a $a\";")
		XCTAssertEqual(try body("($k) { return \"a $k\"; }", "return $this->x(1);"), "$k = 1;\n\t\treturn \"a $k\";")
	}

	func testPlacesThatStay() throws {
		XCTAssertEqual(refusal("() { f(); return 1; }", "return $a && $this->x();"), .place)
		XCTAssertEqual(refusal("() { f(); return 1; }", "return g() + $this->x();"), .place)
		XCTAssertEqual(refusal("() { f(); g(); }", "if ($a) $this->x();"), .place)
		XCTAssertEqual(refusal("() { f(); return 1; }", "while ($this->x()) {}"), .place)
		XCTAssertEqual(refusal("($n) { return $n; }", "return $this->x(...$a);"), .arguments)
		XCTAssertEqual(refusal("($n) { return $n; }", "return $this->x(...);"), .arguments)
		XCTAssertEqual(refusal("($n) { return $n; }", "return $this->x();"), .arguments)
		XCTAssertEqual(refusal("($n) { return 1; }", "return [$this, 'x'];"), .noCalls)
		// One call can change, the other one keeps the method.
		XCTAssertEqual(try body("() { f(); return 1; }", "$b = $this->x(); return $a && $this->x();", stays: true),
		               "f();\n\t\t$b = 1; return $a && $this->x();")
	}

	func testBodiesThatStay() {
		XCTAssertEqual(refusal("($n) { if ($n) { return 1; } return 2; }", "$this->x(1);"), .returns)
		XCTAssertEqual(refusal("($n) { return $this->x($n - 1); }", "$this->x(1);"), .recursive)
		for body in ["yield 1;", "static $n = 0;", "global $n;", "return func_get_args();", "extract($a);", "include 'a.php';", "return __METHOD__;",
		             "return $$a;", "return new class {};"] {
			XCTAssertEqual(refusal("($a) { \(body) }", "$this->x(1);"), .unsupportedBody, body)
		}
		XCTAssertEqual(refusal("(&$n) { $n = 1; }", "$this->x($a);"), .unsupportedBody)
	}

	func testOtherFiles() throws {
		let util = "<?php\nnamespace App;\nuse Lib\\Tool;\nclass Util {\n\tpublic static function ^x($n) { return Tool::make(new Item($n), strlen($n), PHP_EOL); }\n}\n"
		let caller = "<?php\nnamespace Web;\nuse App\\Util;\nfunction run($v) { return Util::x($v); }\n"
		let (texts, plan) = try inline(files: [util, caller])
		XCTAssertTrue(texts[1].contains("return \\Lib\\Tool::make(new \\App\\Item($v), strlen($v), PHP_EOL);"), texts[1])
		XCTAssertTrue(plan.removesDeclaration)
		XCTAssertFalse(texts[0].contains("function"))

		let hidden = "<?php\nclass A {\n\tprivate $p;\n\tfunction ^x() { return $this->p; }\n}\n"
		XCTAssertThrowsError(try inline(files: [hidden, "<?php\nfunction run(A $o) { return $o->x(); }\n"])) {
			XCTAssertEqual($0 as? PHPInlineMethod.Refusal, .hidden)
		}
		let open = hidden.replacingOccurrences(of: "private", with: "public")
		XCTAssertTrue(try inline(files: [open, "<?php\nfunction run(A $o) { return $o->x(); }\n"]).texts[1].contains("return $o->p;"))
		XCTAssertThrowsError(try inline(files: [open, "<?php\nclass B extends A { function x() { return 1; } }\n"])) {
			XCTAssertEqual($0 as? PHPInlineMethod.Refusal, .overridden)
		}
	}

	func testOnlyTheCallAtTheCaret() throws {
		let code = "<?php\nfunction x($n) { return $n + 1; }\necho ^x(1);\necho x(2);\n"
		let (texts, plan) = try inline(files: [code], onlyThis: true)
		XCTAssertEqual(texts[0], "<?php\nfunction x($n) { return $n + 1; }\necho 1 + 1;\necho x(2);\n")
		XCTAssertFalse(plan.removesDeclaration)
	}

	/// A call on an unknown type may mean the method, so it is not deleted.
	func testUncertainPlacesKeepTheDeclaration() throws {
		let code = "<?php\nclass A {\n\tpublic function ^x() { return 1; }\n\tfunction test() { return $this->x(); }\n}\nfunction f($o) { return $o->x(); }\n"
		let (texts, plan) = try inline(files: [code])
		XCTAssertTrue(texts[0].contains("function test() { return 1; }"))
		XCTAssertFalse(plan.removesDeclaration)
		XCTAssertEqual(plan.left, 1)
		// Nobody knows what the interface asks for.
		let list = "<?php\nclass A implements Countable {\n\tpublic function ^count() { return 1; }\n\tfunction test() { return $this->count(); }\n}\n"
		XCTAssertFalse(try inline(files: [list]).plan.removesDeclaration)
	}
}
