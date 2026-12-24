import XCTest
@testable import MinorIDE

final class PHPWritingTests: XCTestCase {
	private func surrounded(_ text: String, _ selection: Range<Int>, _ title: String, _ language: SyntaxLanguage) throws -> String {
		let rope = Rope(text)
		let choice = try XCTUnwrap(Surround.choices(for: language).first { $0.title == title })
		let (range, snippet) = choice.snippet(for: selection, in: rope, indent: "\t")
		return rope.string(in: 0..<range.lowerBound) + snippet.text + rope.string(in: range.upperBound..<rope.byteCount)
	}

	func testSurround() throws {
		XCTAssertEqual(try surrounded("$a = '$1}';\n\n  b();\nc();", 0..<14, "try / catch", .php),
		               "try {\n\t$a = '$1}';\n\n\t  b();\n} catch (\\Throwable $e) {\n\tthrow $e;\n}\nc();")
		XCTAssertEqual(try surrounded("a()\n", 1..<1, "if / else", .go), "if true {\n\ta()\n} else {\n\t\n}\n")
		XCTAssertEqual(try surrounded("<b>x</b>", 0..<8, "{foreach}", .latte), "{foreach $items as $item}\n\t<b>x</b>\n{/foreach}")
		XCTAssertEqual(try surrounded("x", 0..<1, "<div>", .html), "<div>\n\tx\n</div>")
	}

	func testPostfix() {
		func items(_ text: String) -> [String: String] {
			let rope = Rope(text), dot = text.utf8.count
			return Dictionary(uniqueKeysWithValues: PHPPostfix.items(at: dot, caret: dot, in: rope, indent: "\t").map { item in
				let start = item.range.map { rope.byteOffset(of: $0.start, encoding: .utf16) } ?? 0
				return (item.label, rope.string(in: 0..<start) + Snippet(parsing: item.insertText).text)
			})
		}
		XCTAssertEqual(items("$user->all(')', [1]).")["foreach"], "foreach ($user->all(')', [1]) as $item) {\n\t\n}")
		XCTAssertEqual(items("\tnew \\App\\User('a').")["var"], "\t$value = new \\App\\User('a');")
		XCTAssertEqual(items("$a = Foo::$b?->c.")["isset"], "$a = isset(Foo::$b?->c)")
		XCTAssertNil(items("$a = $b.")["if"])
		XCTAssertEqual(items("$a = 1."), [:])
		XCTAssertEqual(items("'x'."), [:])
	}

	@MainActor func testDocComment() {
		let source = "<?php\nclass A {\n\t/**\n\tpublic function f(?int $a, string ...$b): static\n\t{\n\t\tthrow new \\LogicException;\n\t}\n}\n"
		let document = TextDocument(text: source)
		document.language = .php
		let editor = EditorView(document: document)
		editor.setSelections(SelectionSet(caret: 20))
		editor.insertNewlineSmart()
		XCTAssertTrue(editor.rope.string(in: 0..<editor.rope.byteCount).hasPrefix("<?php\nclass A {\n\t/**\n\t * \n\t * @param int|null $a\n\t * @param string ...$b\n\t * @return static\n\t * @throws \\LogicException\n\t */\n\tpublic"),
		              editor.rope.string(in: 0..<editor.rope.byteCount))
	}
}
