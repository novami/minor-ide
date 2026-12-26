import AppKit
import XCTest
@testable import MinorIDE

/// A change of several files is made, taken back and made again as one.
@MainActor
final class WorkspaceEditorTests: XCTestCase {
	private var folder = URL(fileURLWithPath: "/")

	override func setUp() async throws {
		folder = FileManager.default.temporaryDirectory.appendingPathComponent("WorkspaceEditorTests-\(UUID().uuidString)").standardizedFileURL
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
	}

	override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

	private func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: folder.appendingPathComponent(name)) }
	private func read(_ name: String) -> String? { try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }

	/// Replaces `old` in the first line of the files.
	private func rename(_ names: [String], _ old: String, _ new: String, move: (String, String)? = nil) -> WorkspaceEdit {
		let files = names.map { name -> WorkspaceEdit.FileEdit in
			let text = FileDocument.document(for: folder.appendingPathComponent(name))?.text.rope.string ?? read(name) ?? ""
			let at = text.range(of: old).map { text[..<$0.lowerBound].utf16.count } ?? 0
			let range = LSPRange(start: .init(line: 0, character: at), end: .init(line: 0, character: at + old.utf16.count))
			return .init(uri: folder.appendingPathComponent(name).absoluteString, version: nil, edits: [TextEdit(range: range, newText: new)], expected: old)
		}
		return WorkspaceEdit(files: files, moves: move.map { [.init(from: folder.appendingPathComponent($0.0), to: folder.appendingPathComponent($0.1))] } ?? [])
	}

	func testUndoAndRedoOfFilesOpenAndClosed() throws {
		try write("a.php", "show one\nrest\n")
		try write("b.php", "two show\n")
		let doc = try FileDocument.load(folder.appendingPathComponent("b.php")), editor = EditorView(document: doc.text)
		XCTAssertNil(WorkspaceEditor.apply(rename(["a.php", "b.php"], "show", "detail", move: ("a.php", "new/sub/c.php")), encoding: .utf16, title: "Rename"))
		XCTAssertEqual([read("a.php"), read("new/sub/c.php"), editor.rope.string], [nil, "detail one\nrest\n", "two detail\n"])

		// Something else changed since, in both files.
		try write("new/sub/c.php", "above\ndetail one more\nrest\n")
		editor.setSelections(SelectionSet(caret: 0))
		editor.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
		XCTAssertNil(WorkspaceEditor.revert(try XCTUnwrap(WorkspaceEditor.done.last), isRedo: false))
		XCTAssertEqual([read("a.php"), read("new"), editor.rope.string], ["above\nshow one more\nrest\n", nil, "xtwo show\n"])
		XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("new").path))

		XCTAssertNil(WorkspaceEditor.revert(try XCTUnwrap(WorkspaceEditor.undone.last), isRedo: true))
		XCTAssertEqual([read("new/sub/c.php"), editor.rope.string], ["above\ndetail one more\nrest\n", "xtwo detail\n"])
		XCTAssertEqual(WorkspaceEditor.undone.count, 0)
	}

	func testUndoUsesTheStepOfTheEditor() throws {
		try write("a.php", "show")
		try write("b.php", "show")
		let doc = try FileDocument.load(folder.appendingPathComponent("a.php")), editor = EditorView(document: doc.text)
		XCTAssertNil(WorkspaceEditor.apply(rename(["a.php", "b.php"], "show", "detail"), encoding: .utf16, title: "Rename"))
		let change = try XCTUnwrap(WorkspaceEditor.done.last)
		XCTAssertNil(WorkspaceEditor.revert(change, isRedo: false))
		XCTAssertFalse(doc.text.history.canUndo)
		// Taken back in one of them by its own undo, the rest follows.
		XCTAssertNil(WorkspaceEditor.revert(try XCTUnwrap(WorkspaceEditor.undone.last), isRedo: true))
		editor.undo(nil)
		XCTAssertNil(WorkspaceEditor.revert(try XCTUnwrap(WorkspaceEditor.done.last), isRedo: false))
		XCTAssertEqual([editor.rope.string, read("b.php")], ["show", "show\n"])
	}

	func testNothingIsUndoneWhenAPlaceChanged() throws {
		try write("a.php", "show")
		try write("b.php", "show")
		XCTAssertNil(WorkspaceEditor.apply(rename(["a.php", "b.php"], "show", "detail"), encoding: .utf16, title: "Rename"))
		try write("b.php", "details")
		XCTAssertEqual(WorkspaceEditor.revert(try XCTUnwrap(WorkspaceEditor.done.last), isRedo: false)?.contains("b.php"), true)
		XCTAssertEqual([read("a.php"), read("b.php")], ["detail\n", "details"])
	}

	/// The change is in Local History with its files, and can be taken back by the next launch.
	func testChangeStaysInLocalHistory() throws {
		let before = FileDocument.history, history = LocalHistory(root: folder.appendingPathComponent("history"))
		FileDocument.history = history
		defer { FileDocument.history = before }
		try write("a.php", "show ž\n")
		try write("b.php", "show\n")
		XCTAssertNil(WorkspaceEditor.apply(rename(["a.php", "b.php"], "show", "detail", move: ("a.php", "c.php")), encoding: .utf16, title: "Rename “show”"))
		let kept = ChangeHistory(history), saved = try XCTUnwrap(kept.changes(under: folder).first)
		XCTAssertEqual([saved.title, saved.files.last?.before, saved.files.last?.after], ["Rename “show”", "show\n", "detail\n"])
		XCTAssertEqual(kept.changes(under: folder.appendingPathComponent("other")).count, 0)
		let attributes = try FileManager.default.attributesOfItem(atPath: kept.folder.appendingPathComponent(saved.id.uuidString + ".json").path)
		XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)

		XCTAssertNil(WorkspaceEditor.revert(WorkspaceChange(saved), isRedo: false))
		XCTAssertEqual([read("a.php"), read("b.php"), read("c.php")], ["show ž\n", "show\n", nil])
		let undone = try XCTUnwrap(kept.changes(under: folder).first)
		XCTAssertTrue(undone.isUndone && undone.id == saved.id)
		XCTAssertNil(WorkspaceEditor.revert(WorkspaceChange(undone), isRedo: true))
		XCTAssertEqual([read("c.php"), read("b.php")], ["detail ž\n", "detail\n"])
		XCTAssertEqual(kept.changes(under: folder).map(\.isUndone), [false])
		kept.prune(now: Date().addingTimeInterval(15 * 86_400))
		XCTAssertEqual(kept.changes(under: folder).count, 0)
	}

	/// The second file cannot be written, so the first one gets its text back.
	func testFailedChangeLeavesNothingBehind() throws {
		try write("a.php", "show")
		try write("b.php", "show")
		try FileManager.default.createDirectory(at: folder.appendingPathComponent("locked"), withIntermediateDirectories: true)
		try write("locked/b.php", "show")
		let locked = folder.appendingPathComponent("locked").path
		try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: locked + "/b.php")
		try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked)
		defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }
		let count = WorkspaceEditor.done.count
		XCTAssertNotNil(WorkspaceEditor.apply(rename(["a.php", "locked/b.php"], "show", "detail"), encoding: .utf16, title: "Rename"))
		XCTAssertEqual([read("a.php"), read("locked/b.php")], ["show\n", "show"])
		// The new name of a file is taken by a folder that cannot be made.
		XCTAssertNotNil(WorkspaceEditor.apply(rename(["a.php"], "show", "detail", move: ("a.php", "locked/new/a.php")), encoding: .utf16, title: "Rename"))
		XCTAssertEqual(read("a.php"), "show\n")
		XCTAssertEqual(WorkspaceEditor.done.count, count)
	}
}
