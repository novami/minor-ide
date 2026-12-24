import XCTest
@testable import MinorIDE

final class PHPHighlightTests: XCTestCase {
	private func kinds(_ line: String) -> [String: TokenKind] {
		var state = LexState.start
		var tokens: [Token] = []
		let bytes = Array(line.utf8)
		PHPLexer().lex(bytes[...], state: &state, tokens: &tokens)
		var out: [String: TokenKind] = [:]
		for t in tokens { out[String(decoding: bytes[t.start..<t.start + t.length], as: UTF8.self)] = t.kind }
		return out
	}

	func testMagicConstantsAndDie() {
		let k = kinds("<?php die(__CLASS__ . __line__);")
		XCTAssertEqual(k["die"], .keyword)
		XCTAssertEqual(k["__CLASS__"], .constant)
		XCTAssertEqual(k["__line__"], .constant)
	}

	func testSQLInStrings() {
		let k = kinds("<?php $db->query('SELECT count(*), date FROM users WHERE id = ? AND n = 5'); $x->order('Update of a');")
		XCTAssertEqual(k["SELECT"], .keyword)
		XCTAssertEqual(k["count"], .function)
		XCTAssertEqual(k["?"], .variable)
		XCTAssertEqual(k["5"], .number)
		// Not a statement, and what follows is PHP again.
		XCTAssertEqual(k["Update of a'"], .string)
		XCTAssertEqual(k["order"], .function)
		XCTAssertEqual(kinds("<?php $a = \"UPDATE a SET b = {$x->y} WHERE c = 'FROM'\";")["{$x->y}"], .variable)
		XCTAssertNil(kinds("<?php $a = \"UPDATE a SET b = 1 WHERE c = 'FROM'\";")["FROM"])
	}

	func testSQLOverLines() {
		var state = LexState.start
		var tokens: [Token] = []
		for line in ["<?php $a = <<<SQL", "\tselect a", "\tSQL . '", "  FROM x", "  WHERE b = \\'SELECT\\'", "' . 1;"] {
			tokens = []
			PHPLexer().lex(Array(line.utf8)[...], state: &state, tokens: &tokens)
			if line.contains("select") { XCTAssertEqual(tokens.first { $0.kind == .keyword }?.length, 6) }
		}
		XCTAssertEqual(tokens.last?.kind, .number)
	}
}
