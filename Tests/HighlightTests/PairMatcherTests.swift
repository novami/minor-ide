import XCTest
@testable import MinorIDE

final class PairMatcherTests: XCTestCase {
	/// The text with the pair at the caret ("|") wrapped in «».
	private func marked(_ source: String, _ language: SyntaxLanguage) -> String {
		let parts = source.components(separatedBy: "|")
		let text = parts.joined()
		let rope = Rope(text)
		let highlighter = SyntaxHighlighter(lexer: language.lexer, lineCount: rope.lineCount)
		guard let pair = PairMatcher(rope: rope, language: language, highlighter: highlighter).pair(at: parts[0].utf8.count) else { return text }
		var bytes = Array(text.utf8)
		for offset in [pair.close, pair.open] {
			bytes.replaceSubrange(offset...offset, with: Array("«".utf8) + [bytes[offset]] + Array("»".utf8))
		}
		return String(decoding: bytes, as: UTF8.self)
	}

	func testBrackets() {
		XCTAssertEqual(marked("<?php\nif (|f(1)) {\n}", .php), "<?php\nif «(»f(1)«)» {\n}")
		XCTAssertEqual(marked("<?php\nif (f(1))| {\n}", .php), "<?php\nif «(»f(1)«)» {\n}")
		XCTAssertEqual(marked("<?php\nfunction f() |{\n\t$a = '}'; // }\n\tif ($a) { }\n}\n", .php),
		               "<?php\nfunction f() «{»\n\t$a = '}'; // }\n\tif ($a) { }\n«}»\n")
		XCTAssertEqual(marked("<?php\nf(g()|, [1]);", .php), "<?php\nf(g«(»«)», [1]);")
		XCTAssertEqual(marked("<?php\n$a = '(|x';", .php), "<?php\n$a = '(x';")
		XCTAssertEqual(marked("<?php\nf(|", .php), "<?php\nf(")
		XCTAssertEqual(marked("<p>|{if $a}{$b}{/if}</p>", .latte), "<p>«{»if $a«}»{$b}{/if}</p>")
	}

	func testTemplatesInTemplates() {
		XCTAssertEqual(marked("a = |`x ${b ? `y ${c}` : '`'} z`", .javascript), "a = «`»x ${b ? `y ${c}` : '`'} z«`»")
		XCTAssertEqual(marked("a = `x ${b ? |`y ${c}` : '`'} z`", .javascript), "a = `x ${b ? «`»y ${c}«`» : '`'} z`")
		XCTAssertEqual(marked("a = `x $|{b({ c: `}` })} z`", .javascript), "a = `x $«{»b({ c: `}` })«}» z`")
		XCTAssertEqual(marked("a = |`x ${b}\n'y' ${`c`} z\n`", .javascript), "a = «`»x ${b}\n'y' ${`c`} z\n«`»")
		XCTAssertEqual(marked("a = `x ${b}\n'y' ${`c`} z\n`|", .javascript), "a = «`»x ${b}\n'y' ${`c`} z\n«`»")
		// Rather nothing than the quote of another template.
		XCTAssertEqual(marked("a = |`x ${b(`c\nd`)} y`", .javascript), "a = `x ${b(`c\nd`)} y`")
		XCTAssertEqual(marked("a = `x ${b(`c\nd`)} y`|", .javascript), "a = `x ${b(`c\nd`)} y`")
		XCTAssertEqual(marked("a = `x ${b(|`c\nd`)} y`", .javascript), "a = `x ${b(«`»c\nd«`»)} y`")
	}

	func testQuotes() {
		XCTAssertEqual(marked("<?php\n$a = |'it\\'s' . 'b';", .php), "<?php\n$a = «'»it\\'s«'» . 'b';")
		XCTAssertEqual(marked("<?php\n$a = \"x $b 'c'\"|;", .php), "<?php\n$a = «\"»x $b 'c'«\"»;")
		XCTAssertEqual(marked("<?php\n$a = '|';", .php), "<?php\n$a = «'»«'»;")
		// A string over several lines, from both ends.
		let sql = "<?php\nq('a', «\"»SELECT 'x'\n$b\n\tFROM t«\"», 'c');"
		XCTAssertEqual(marked("<?php\nq('a', |\"SELECT 'x'\n$b\n\tFROM t\", 'c');", .php), sql)
		XCTAssertEqual(marked("<?php\nq('a', \"SELECT 'x'\n$b\n\tFROM t\"|, 'c');", .php), sql)
		// Quotes in a heredoc are text.
		XCTAssertEqual(marked("<?php\n$a = <<<X\n don|'t\nX;\n$b = 'c';", .php), "<?php\n$a = <<<X\n don't\nX;\n$b = 'c';")
		XCTAssertEqual(marked("<a title=|\"it's {$x|date:'Y'}\" n:if=\"$a\">", .latte),
		               "<a title=«\"»it's {$xdate:'Y'}«\"» n:if=\"$a\">")
		XCTAssertEqual(marked("<a n:if=|\"$a\">", .latte), "<a n:if=«\"»$a«\"»>")
		XCTAssertEqual(marked("<a title=\"{_|\"x\"}\">", .latte), "<a title=\"{_«\"»x«\"»}\">")
	}
}
