import XCTest
@testable import MinorIDE

/// Imports that a language server changes with a moved file join those found without it.
final class FileRenamesTests: XCTestCase {
	private let a = URL(fileURLWithPath: "/p/a.ts"), b = URL(fileURLWithPath: "/p/b.ts")
	private let texts = ["a.ts": "import '@/x'\nimport '#x'\nimport './x'\nlet é = '#x', y = 1\n", "b.ts": "import '#x'\n"]

	/// Changes `old` on a line, at most three characters long as in the texts above.
	private func change(_ line: Int, _ start: Int, _ end: Int, _ text: String) -> TextEdit {
		TextEdit(range: LSPRange(start: .init(line: line, character: start), end: .init(line: line, character: end)), newText: text)
	}

	func testAddsWhatIsMissing() throws {
		var edit = WorkspaceEdit(files: [.init(uri: a.absoluteString, version: nil, edits: [change(0, 8, 11, "@/y")], expected: nil, expectedTexts: ["@/x"])])
		edit.possible = [.init(url: a, edit: change(1, 8, 10, "#y"), expected: "#x", note: "", isChangeable: true), .init(url: b, edit: change(0, 0, 6, "x"), expected: "import", note: "", isChangeable: true)]
		let server = WorkspaceEdit(files: [
			.init(uri: b.absoluteString, version: nil, edits: [change(0, 8, 10, "#y")], expected: nil),
			// The first is written in its own way, the third is right and the last is no quoted text.
			.init(uri: a.absoluteString, version: nil, edits: [change(0, 8, 11, "./y"), change(1, 8, 10, "#y"), change(2, 8, 11, "#y"), change(3, 9, 11, "#y"), change(3, 14, 15, "z"), change(3, 14, 14, ", 'z'")], expected: nil),
			.init(uri: "file:///other/c.ts", version: nil, edits: [change(0, 8, 10, "#y")], expected: nil),
		])
		edit.add(imports: server, encoding: .utf16) { url in
			texts[url.lastPathComponent].map { (Rope($0), url.lastPathComponent == "a.ts" ? [34..<37] : []) }
		}
		XCTAssertEqual(edit.files.map(\.uri), [a, b].map(\.absoluteString))
		XCTAssertEqual(edit.files.map { $0.edits.map { "\($0.range.start.line) \($0.newText)" } }, [["0 @/y", "1 #y", "3 #y"], ["0 #y"]])
		XCTAssertEqual(edit.files.map(\.expectedTexts), [["@/x", "#x"], ["#x"]])
		// What the server knows need not be asked about.
		XCTAssertEqual(edit.possible.map(\.url), [b])
	}
}
