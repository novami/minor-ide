import XCTest
@testable import MinorIDE

final class PHPExtractVariableTests: XCTestCase {
	/// Selection is marked with `^` and `~`.
	private func extract(_ marked: String, name: String? = nil) throws -> String {
		var bytes = Array(marked.utf8)
		let open = try XCTUnwrap(bytes.firstIndex(of: UInt8(ascii: "^")))
		bytes.remove(at: open)
		let close = try XCTUnwrap(bytes.firstIndex(of: UInt8(ascii: "~")))
		bytes.remove(at: close)
		let plan = try PHPExtractVariable.prepare(source: bytes, selection: open..<close)
		var result = bytes
		for (range, text) in try plan.edits(name: name ?? plan.suggestedName).reversed() {
			result.replaceSubrange(range, with: Array(text.utf8))
		}
		return String(decoding: result, as: UTF8.self)
	}

	private func refusal(_ marked: String) -> PHPExtractVariable.Refusal? {
		do { _ = try extract(marked) } catch { return error as? PHPExtractVariable.Refusal }
		return nil
	}

	func testExtractsBeforeStatementKeepingIndent() throws {
		let out = try extract("<?php\nfunction f($u) {\n\tif ($u) {\n\t\techo ^$u->getName()~ . 'x';\n\t}\n}\n")
		XCTAssertEqual(out, "<?php\nfunction f($u) {\n\tif ($u) {\n\t\t$name = $u->getName();\n\t\techo $name . 'x';\n\t}\n}\n")
	}

	func testExtractsFromStartOfStatement() throws {
		XCTAssertEqual(try extract("<?php\n^strlen($a)~ > 3 ? 1 : 2;\n", name: "n"), "<?php\n$n = strlen($a);\n$n > 3 ? 1 : 2;\n")
	}

	func testTakenNameIsRefused() {
		XCTAssertThrowsError(try extract("<?php\n$v = 1;\necho ^$a + 1~;\n", name: "v")) {
			XCTAssertEqual($0 as? PHPExtractVariable.Refusal, .taken)
		}
	}

	func testSuggestionAvoidsUsedNames() throws {
		let out = try extract("<?php\n$result = 1;\necho ^$a + 1~;\n")
		XCTAssertTrue(out.contains("$result2 = $a + 1;"))
	}

	func testRefusesWhatWouldChangeBehaviour() {
		XCTAssertEqual(refusal("<?php\nif ($a && ^f()~) { g(); }\n"), .conditional)
		XCTAssertEqual(refusal("<?php\n$x = $a ?? ^$b['k']~;\n"), .conditional)
		XCTAssertEqual(refusal("<?php\nwhile (^f()~ > 1) { g(); }\n"), .loop)
		XCTAssertEqual(refusal("<?php\n^$a['k']~ = 1;\n"), .assignmentTarget)
		XCTAssertEqual(refusal("<?php\nfunction f($a = ^g()~) {}\n"), .notExtractable)
		XCTAssertEqual(refusal("<?php\nif ($a) echo ^f()~;\n"), .noBlock)
		XCTAssertEqual(refusal("<?php\necho $a?->b(^f()~);\n"), .conditional)
		XCTAssertEqual(refusal("<?php\necho isset(^$a['k']~);\n"), .notExtractable)
		XCTAssertEqual(refusal("<?php\necho ^($i = 1) + 2~;\n"), .sideEffects)
		XCTAssertEqual(refusal("<?php\necho \"a ^$b->c~ d\";\n"), .inString)
		XCTAssertEqual(refusal("<?php\necho ^$a~ + 1;\n"), .noExpression)
		XCTAssertEqual(refusal("<?php\n$f = function () use (^&$a~) {};\n"), .notExtractable)
	}

	func testAcceptsOnceEvaluatedParts() throws {
		_ = try extract("<?php\nforeach (^f()~ as $x) { g($x); }\n")
		_ = try extract("<?php\nfor ($i = 0; $i < 3; $i++) { echo ^h($i)~; }\n")
		_ = try extract("<?php\nif (^f()~ && $b) { g(); }\n")
	}
}
