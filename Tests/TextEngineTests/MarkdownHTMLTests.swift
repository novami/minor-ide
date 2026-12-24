import XCTest
@testable import MinorIDE

final class MarkdownHTMLTests: XCTestCase {
	private func html(_ text: String) -> String { MarkdownHTML.body(text) { $0 == "a.png" ? "data:x" : nil }.replacing("\n", with: "") }

	func testBlocks() {
		XCTAssertEqual(html("# A `b`\ntext\nmore\n\nTitle\n==="), "<h1 id=\"a-b\">A <code>b</code></h1><p>textmore</p><h1 id=\"title\">Title</h1>")
		XCTAssertEqual(html("```php\n<?php $a **b**\n```\n---"), "<pre><code>&lt;?php $a **b**</code></pre><hr>")
		XCTAssertEqual(html("- a\n  - b\n- [x] c\n\n3. d"), "<ul><li>a<ul><li>b</li></ul></li><li class=\"task\"><input type=\"checkbox\" disabled checked> c</li></ul><ol start=\"3\"><li>d</li></ol>")
		XCTAssertEqual(html("> a\n> b"), "<blockquote><p>ab</p></blockquote>")
		XCTAssertEqual(html("| a | b |\n|---|--:|\n| 1 \\| 2 | *c* |"), "<table><tr><th>a</th><th style=\"text-align: right\">b</th></tr><tr><td>1 | 2</td><td style=\"text-align: right\"><em>c</em></td></tr></table>")
	}

	func testInline() {
		XCTAssertEqual(html("**a** _b_ ~~c~~ snake_case_name 2 * 3 * 4"), "<p><strong>a</strong> <em>b</em> <del>c</del> snake_case_name 2 * 3 * 4</p>")
		XCTAssertEqual(html("[a `x`](https://e.cz/?a=1&b=2) ![p](a.png) ![q](b.png) \\*x\\*"),
		               "<p><a href=\"https://e.cz/?a=1&amp;b=2\">a <code>x</code></a> <img alt=\"p\" src=\"data:x\"> [q] *x*</p>")
		XCTAssertEqual(html("see https://e.cz/a_b_c."), "<p>see <a href=\"https://e.cz/a_b_c\">https://e.cz/a_b_c</a>.</p>")
	}

	func testNothingRuns() {
		let result = html("<script>alert(1)</script> [x](javascript:alert(1)) <img src=x onerror=y> a < b \"q\"")
		XCTAssertFalse(result.contains("<script") || result.contains("javascript:") || result.contains("onerror"), result)
		XCTAssertTrue(result.contains("a &lt; b &quot;q&quot;"), result)
	}

	@MainActor func testClipboardHistoryAndScratches() throws {
		for text in ["a", "b", "a"] { ClipboardHistory.add(text) }
		XCTAssertEqual(ClipboardHistory.texts.prefix(2), ["a", "b"])
		XCTAssertEqual(ClipboardHistory.title(of: "\n  x y\nz"), "x y")
		let first = try ScratchFiles.make(ending: "php", text: "<?php"), second = try ScratchFiles.make(ending: "php", text: "")
		XCTAssertEqual([first, second].map(\.lastPathComponent), ["scratch.php", "scratch_2.php"])
		XCTAssertTrue(ScratchFiles.contains(first))
		XCTAssertEqual(ScratchFiles.all.count, 2)
		for url in [first, second] { try FileManager.default.removeItem(at: url) }
	}
}
