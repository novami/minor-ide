import XCTest
@testable import MinorIDE

final class CompanionServerTests: XCTestCase {
	func testListsAreJoined() {
		let range: JSONValue = ["start": ["line": 0, "character": 1], "end": ["line": 0, "character": 2]]
		let list = CompletionList(CompanionServer.joined(
			["items": [["label": "a", "textEditText": ".a"]], "itemDefaults": ["editRange": range, "insertTextFormat": 2]],
			[["label": "@click"]]))
		XCTAssertEqual(list.items.map(\.label), ["a", "@click"])
		XCTAssertEqual(list.items[0].insertText, ".a")
		XCTAssertEqual(list.items[0].range?.start.character, 1)
		XCTAssertTrue(list.items[0].isSnippet)
		XCTAssertFalse(list.items[1].isSnippet)
		XCTAssertNil(list.items[1].range)
	}

	func testDescriptionsAreJoined() {
		func text(_ own: JSONValue, _ other: JSONValue) -> JSONValue? { CompanionServer.described(own, other)["contents"]?["value"] }
		let one: JSONValue = ["contents": ["kind": "markdown", "value": "one"]], two: JSONValue = ["contents": ["kind": "markdown", "value": "two"]]
		XCTAssertEqual(text(one, two), "one\n\ntwo")
		XCTAssertEqual(text(one, ["contents": ["kind": "markdown", "value": ""]]), "one")
		XCTAssertEqual(text(.null, two), "two")
		XCTAssertEqual(text(one, .null), "one")
	}

	/// An item is asked about where it came from.
	func testItemsGoBackToTheirServer() async throws {
		let companion = CompanionServer(LanguageServer(root: URL(fileURLWithPath: "/p")) { _ in throw LSPError.notRunning }, ending: ".vue")
		let items = CompanionServer.joined([["label": "own"]], [["label": "other"]])["items"]?.arrayValue ?? []
		let own = try await companion.answer("completionItem/resolve", items[0]) { .null }
		XCTAssertNil(own)
		do {
			_ = try await companion.answer("completionItem/resolve", items[1]) { .null }
			XCTFail("asked the first one")
		} catch LSPError.notRunning {}
		let script = try await companion.answer("textDocument/completion", ["textDocument": ["uri": "file:///a.ts"]]) { .null }
		XCTAssertNil(script)
	}
}
