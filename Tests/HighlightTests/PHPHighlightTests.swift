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

	/// A constant has one colour where it is declared and where it is used, however it is written.
	func testConstantsOfAClass() {
		for line in ["<?php const int MaxItems = 5;", "<?php const MaxItems = 5;", "<?php case MaxItems;", "<?php case MaxItems = 'a';", "<?php $a = self::MaxItems;"] {
			XCTAssertEqual(kinds(line)["MaxItems"], .constant, line)
		}
		XCTAssertEqual(kinds("<?php const Item Max = 5;")["Item"], .type)
		let k = kinds("<?php case 'x': break; case Kind::Other: $a->max = Item::class; Item::make();")
		XCTAssertEqual(k["break"], .keyword)
		XCTAssertEqual(k["Kind"], .type)
		XCTAssertEqual(k["Other"], .constant)
		XCTAssertEqual(k["max"], .property)
		XCTAssertEqual(k["class"], .keyword)
		XCTAssertEqual(k["make"], .function)
	}

	func testConstantsInLatte() {
		var state = LexState.start, tokens: [Token] = []
		let bytes = Array("{=State::Paid}{=$a->paid}{State::class}{State::all()}{count($a)}{_('x')}{/if}".utf8)
		LatteLexer().lex(bytes[...], state: &state, tokens: &tokens)
		func kind(_ name: String) -> TokenKind? { tokens.first { bytes[$0.start..<$0.end].elementsEqual(name.utf8) }?.kind }
		XCTAssertEqual(["Paid", "paid", "class", "all", "count", "{_", "{/if"].map(kind), [.constant, .property, .keyword, .function, .function, .macro, .macro])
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
