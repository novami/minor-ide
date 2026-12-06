import XCTest
@testable import MinorIDE

final class PHPExtractMethodTests: XCTestCase {
	/// Selection is marked with `^` and `~`.
	private func extract(_ marked: String, name: String = "run", index: PHPIndex? = nil) throws -> String {
		var bytes = Array(marked.utf8)
		let open = try XCTUnwrap(bytes.firstIndex(of: UInt8(ascii: "^")))
		bytes.remove(at: open)
		let close = try XCTUnwrap(bytes.firstIndex(of: UInt8(ascii: "~")))
		bytes.remove(at: close)
		let plan = try PHPExtractMethod.prepare(source: bytes, selection: open..<close, index: index)
		var result = bytes
		for (range, text) in try plan.edits(name: name).reversed() {
			result.replaceSubrange(range, with: Array(text.utf8))
		}
		return String(decoding: result, as: UTF8.self)
	}

	private func refusal(_ marked: String) -> PHPExtractMethod.Refusal? {
		do { _ = try extract(marked) } catch { return error as? PHPExtractMethod.Refusal }
		return nil
	}

	func testParametersAndOneReturnedValue() throws {
		let out = try extract("<?php\nclass A {\n\tfunction f($a, $b) {\n\t\t^$sum = $a + $b;\n\t\t$sum *= 2;~\n\t\treturn $sum;\n\t}\n}\n")
		XCTAssertEqual(out, """
		<?php
		class A {
			function f($a, $b) {
				$sum = $this->run($a, $b);
				return $sum;
			}

			private function run($a, $b) {
				$sum = $a + $b;
				$sum *= 2;
				return $sum;
			}
		}

		""")
	}

	func testTailReturnIsKept() throws {
		let out = try extract("<?php\nfunction f($a) {\n\t$b = 1;\n\t^$c = $a + $b;\n\treturn $c;~\n}\n")
		XCTAssertTrue(out.contains("\treturn run($a, $b);\n}"), out)
		XCTAssertTrue(out.contains("function run($a, $b) {\n\t$c = $a + $b;\n\treturn $c;\n}"), out)
	}

	func testTwoValuesAreReturnedAsList() throws {
		let out = try extract("<?php\nfunction f($x) {\n\t^$a = $x;\n\t$b = $x + 1;~\n\treturn $a + $b;\n}\n")
		XCTAssertTrue(out.contains("[$a, $b] = run($x);"), out)
		XCTAssertTrue(out.contains("return [$a, $b];"), out)
	}

	func testRefusals() {
		XCTAssertEqual(refusal("<?php\nfunction f($a) {\n\t^if ($a) { return 1; }~\n\treturn 2;\n}\n"), .controlFlow)
		XCTAssertEqual(refusal("<?php\nfunction f(&$a) {\n\t^$a = 1;~\n}\n"), .reference)
		XCTAssertEqual(refusal("<?php\nfunction f() {\n\t^$x = 1;~\n\t$g = function () { $y = 1; };\n}\n"), nil)
		XCTAssertEqual(refusal("<?php\nfunction f() {\n\t^$x = compact('a');~\n}\n"), .scopeAccess)
	}

	func testPassesByReferenceToFunctionsDeclaredInTheFile() throws {
		let out = try extract("<?php\nfunction add(array &$list, $v) { $list[] = $v; }\nfunction f($items) {\n\t^add($items, 1);~\n\treturn $items;\n}\n")
		XCTAssertTrue(out.contains("$items = run($items);"), out)
	}

	func testReferenceParametersFromOtherFilesComeFromTheIndex() throws {
		let index = PHPIndex()
		index.update("lib.php", source: Array("<?php\nclass Stack { public function fill(array &$into, $n) {} }\nfunction shuffleIt(array &$a) {}\n".utf8))
		let out = try extract("<?php\nfunction f($items, $s) {\n\t^$s->fill($items, 2);\n\tshuffleIt($items);~\n\treturn $items;\n}\n", index: index)
		XCTAssertTrue(out.contains("$items = run($s, $items);"), out)
	}
}
