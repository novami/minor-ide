import XCTest
@testable import MinorIDE

@MainActor
final class InlayHintTests: XCTestCase {
	private func editor(_ text: String) -> EditorView {
		EditorView(document: TextDocument(text: text))
	}

	func testHintsMakeRoomInTheLine() {
		let editor = editor("f(1, 2)\nplain")
		let before = (0...7).map { editor.x(of: $0, line: 0) }, plain = editor.x(of: 10, line: 1)
		editor.document.setInlayHints([InlayHint(offset: 5, label: "b:"), InlayHint(offset: 2, label: "a:")])
		let after = (0...7).map { editor.x(of: $0, line: 0) }
		XCTAssertEqual(after[1], before[1])
		XCTAssertGreaterThan(after[2], before[2])
		XCTAssertEqual(after[4] - before[4], after[2] - before[2], accuracy: 0.01)
		XCTAssertEqual(after[7] - before[7], 2 * (after[2] - before[2]), accuracy: 0.01)
		XCTAssertEqual(editor.x(of: 10, line: 1), plain)
		editor.document.setInlayHints([])
		XCTAssertEqual((0...7).map { editor.x(of: $0, line: 0) }, before)
	}

	func testWrappingTakesTheirRoomBack() {
		let editor = editor("f(1, 2)")
		let before = editor.x(of: 7, line: 0)
		defer { EditorView.wrapsLines = false }
		editor.document.setInlayHints([InlayHint(offset: 2, label: "a:")])
		XCTAssertGreaterThan(editor.x(of: 7, line: 0), before)
		EditorView.wrapsLines = true
		editor.wrapSettingsChanged()
		XCTAssertEqual(editor.x(of: 7, line: 0), before)
		EditorView.wrapsLines = false
		editor.wrapSettingsChanged()
		XCTAssertGreaterThan(editor.x(of: 7, line: 0), before)
	}

	func testHintsFollowEdits() {
		let editor = editor("f(1, 2)")
		editor.document.setInlayHints([InlayHint(offset: 2, label: "a:"), InlayHint(offset: 5, label: "b:")])
		editor.setSelections(SelectionSet(caret: 0))
		editor.insertText("xx\n", replacementRange: NSRange(location: NSNotFound, length: 0))
		XCTAssertEqual(editor.document.inlayHints.map(\.offset), [5, 8])
		XCTAssertEqual(editor.document.inlayHints(line: 0).count, 0)
		XCTAssertEqual(editor.document.inlayHints(line: 1).count, 2)
	}

	func testDecodesTheAnswerOfAServer() throws {
		let json = try JSONDecoder().decode(JSONValue.self, from: Data(#"[{"position":{"line":1,"character":2},"label":[{"value":"name:"}],"kind":2},{"position":{"line":9,"character":0},"label":"x"},{"position":{"line":0,"character":1},"label":" int"}]"#.utf8))
		XCTAssertEqual(LanguageServer.decodeInlayHints(json, in: Rope("ab\ncdef"), encoding: .utf8), [InlayHint(offset: 5, label: "name:"), InlayHint(offset: 1, label: "int")])
	}

	func testPHPHints() {
		let library = "<?php namespace Lib; class User { function find(int $id, #[A(')')] string $x = ')', &...$rest): ?User {} } function make(string $name, $strict = false): User {} function one($a) {}"
		let index = PHPIndex()
		index.update("lib.php", source: Array(library.utf8))
		let main = "<?php use Lib\\User; use function Lib\\make; use function Lib\\one; $u = make('a', true); one(1); function f(User $b, $c) { $d = $b->find($c, 'x', 3, name: 4); $e = [1]; }"
		let tree = PHPParser.parse(Array(main.utf8))
		XCTAssertEqual(tree.diagnostics, [])
		let hints = PHPMemberInspector.hints(in: tree, path: "main.php", index: index) { $0 == "lib.php" ? Array(library.utf8) : nil }
		var shown = Array(main.utf8)
		for hint in hints.sorted(by: { $0.offset > $1.offset }) { shown.insert(contentsOf: Array("<\(hint.label)>".utf8), at: hint.offset) }
		XCTAssertEqual(String(decoding: shown, as: UTF8.self), "<?php use Lib\\User; use function Lib\\make; use function Lib\\one; $u<User> = make(<name:>'a', <strict:>true); one(1); function f(User $b, $c) { $d<User> = $b->find($c, <x:>'x', <...rest:>3, name: 4); $e = [1]; }")
	}
}
