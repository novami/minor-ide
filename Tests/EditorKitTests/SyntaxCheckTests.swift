import XCTest
@testable import MinorIDE

@MainActor
final class SyntaxCheckTests: XCTestCase {
	private func wait(for doc: TextDocument, count: Int) async {
		for _ in 0..<300 where doc.diagnostics.count != count { try? await Task.sleep(for: .milliseconds(10)) }
	}

	func testErrorsFollowTheTextAndTheLanguage() async {
		let editor = EditorView(text: "<?php\n$a = );\n")
		let doc = editor.document
		doc.language = .php
		XCTAssertTrue(doc.showsDiagnostics)
		await wait(for: doc, count: 1)
		XCTAssertEqual(doc.diagnostics.map(\.source), ["PHP"])
		XCTAssertEqual(doc.diagnostics.map(\.severity), [.error])

		editor.replace([(11..<12, "1")])
		await wait(for: doc, count: 0)
		XCTAssertEqual(doc.diagnostics, [])

		editor.replace([(11..<12, ")")])
		await wait(for: doc, count: 1)
		doc.language = nil
		XCTAssertEqual(doc.diagnostics, [])
		XCTAssertFalse(doc.showsDiagnostics)
	}
}
