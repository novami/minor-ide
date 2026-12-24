import XCTest
@testable import MinorIDE

final class StructuralSelectionTests: XCTestCase {
	/// What is selected step by step from the caret at `|`.
	@MainActor private func steps(_ text: String, _ language: SyntaxLanguage?, count: Int) -> [String] {
		let caret = text.utf8.distance(from: text.startIndex, to: text.firstIndex(of: "|") ?? text.startIndex)
		let document = TextDocument(text: text.replacing("|", with: "", maxReplacements: 1))
		document.language = language
		let editor = EditorView(document: document)
		editor.setSelections(SelectionSet(caret: caret))
		var result: [String] = []
		for _ in 0..<count {
			editor.extendSelection(nil)
			result.append(editor.rope.string(in: editor.selections.primary.range))
		}
		for _ in 0..<count { editor.shrinkSelection(nil) }
		XCTAssertEqual(editor.selections, SelectionSet(caret: caret))
		return result
	}

	@MainActor func testPHP() {
		XCTAssertEqual(steps("<?php\nif ($a) {\n\trun($us|er->name, 'x y');\n}\n", .php, count: 7), [
			"user", "$user", "$user->name", "$user->name, 'x y'", "($user->name, 'x y')", "run($user->name, 'x y')", "run($user->name, 'x y');",
		])
		XCTAssertEqual(steps("<?php f('one t|wo');", .php, count: 3), ["two", "one two", "'one two'"])
	}

	@MainActor func testGoAndPlainText() {
		XCTAssertEqual(steps("func a() {\n\tb(x[i|])\n}\n", .go, count: 6), ["i", "[i]", "x[i]", "(x[i])", "b(x[i])", "\tb(x[i])\n"])
		XCTAssertEqual(steps("one t|wo\nthree", nil, count: 3), ["two", "one two", "one two\n"])
	}

	@MainActor func testOccurrences() {
		let document = TextDocument(text: "<?php $user = user($user, 'user'); // $user\n$users;")
		document.language = .php
		let editor = EditorView(document: document)
		editor.setSelections(SelectionSet(caret: 9))
		XCTAssertEqual(editor.findOccurrences().map(\.lowerBound), [7, 20])
		editor.setSelections(SelectionSet(caret: 0))
		XCTAssertEqual(editor.findOccurrences(), [])
	}
}
