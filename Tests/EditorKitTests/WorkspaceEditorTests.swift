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
		let kept = ChangeHistory(history), saved = try XCTUnwrap(newest(kept))
		XCTAssertEqual([saved.title, saved.files.last?.before, saved.files.last?.after], ["Rename “show”", "show\n", "detail\n"])
		XCTAssertEqual(kept.changes(of: folder.appendingPathComponent("other")).count, 0)
		let attributes = try FileManager.default.attributesOfItem(atPath: kept.folder.appendingPathComponent(saved.id.uuidString + ".json").path)
		XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)

		XCTAssertNil(WorkspaceEditor.revert(change(saved), isRedo: false))
		XCTAssertEqual([read("a.php"), read("b.php"), read("c.php")], ["show ž\n", "show\n", nil])
		let undone = try XCTUnwrap(newest(kept))
		XCTAssertEqual(undone.id, saved.id)
		XCTAssertEqual(kept.changes(of: folder).map(\.isUndone), [true])
		XCTAssertNil(WorkspaceEditor.revert(change(undone), isRedo: true))
		XCTAssertEqual([read("c.php"), read("b.php")], ["detail ž\n", "detail\n"])
		XCTAssertEqual(kept.changes(of: folder).map(\.isUndone), [false])
	}

	private func newest(_ kept: ChangeHistory) -> ChangeHistory.Change? { kept.changes(of: folder).first.flatMap { kept.change($0.id) } }

	private func change(_ saved: ChangeHistory.Change, only names: [String]? = nil) -> WorkspaceChange {
		WorkspaceChange(id: saved.id, date: saved.date, title: saved.title, files: saved.files.filter { file in names?.contains { file.origin.hasSuffix("/" + $0) } ?? true }.map(WorkspaceChange.File.init))
	}

	/// One file of a change is taken back, the others and their undo stay.
	func testPartOfAChange() throws {
		let before = FileDocument.history, history = LocalHistory(root: folder.appendingPathComponent("history")), kept = ChangeHistory(history)
		FileDocument.history = history
		defer { FileDocument.history = before }
		for name in ["a.php", "b.php", "c.php"] { try write(name, "show\n") }
		XCTAssertNil(WorkspaceEditor.apply(rename(["a.php", "b.php", "c.php"], "show", "detail", move: ("a.php", "d.php")), encoding: .utf16, title: "Rename"))
		XCTAssertNil(WorkspaceEditor.revert(change(try XCTUnwrap(newest(kept)), only: ["a.php"]), isRedo: false))
		XCTAssertEqual([read("a.php"), read("d.php"), read("b.php"), read("c.php")], ["show\n", nil, "detail\n", "detail\n"])
		let part = try XCTUnwrap(kept.changes(of: folder.appendingPathComponent("a.php")).first)
		XCTAssertEqual(part.places.map(\.isUndone), [true, false, false])
		XCTAssertFalse(part.isUndone)
		XCTAssertEqual([WorkspaceEditor.done.last?.files.count, WorkspaceEditor.undone.last?.files.count], [2, 1])
		// The rest by the menu, then all of it again.
		XCTAssertNil(WorkspaceEditor.revert(try XCTUnwrap(WorkspaceEditor.done.last), isRedo: false))
		XCTAssertEqual(kept.changes(of: folder).first?.isUndone, true)
		XCTAssertNil(WorkspaceEditor.revert(try XCTUnwrap(WorkspaceEditor.undone.last), isRedo: true))
		XCTAssertEqual([read("a.php"), read("d.php"), read("b.php"), read("c.php")], [nil, "detail\n", "detail\n", "detail\n"])
	}

	/// A folder moves with a file that changes in it, and all of it is taken back together.
	func testMovedFolder() throws {
		let before = FileDocument.history, history = LocalHistory(root: folder.appendingPathComponent("history")), kept = ChangeHistory(history)
		FileDocument.history = history
		defer { FileDocument.history = before }
		try FileManager.default.createDirectory(at: folder.appendingPathComponent("old/deep"), withIntermediateDirectories: true)
		for name in ["old/a.php", "old/deep/b.php", "c.php"] { try write(name, "show\n") }
		let doc = try FileDocument.load(folder.appendingPathComponent("old/deep/b.php")), editor = EditorView(document: doc.text)
		XCTAssertNil(WorkspaceEditor.apply(rename(["old/a.php", "c.php"], "show", "detail", move: ("old", "new/place")), encoding: .utf16, title: "Move"))
		XCTAssertEqual([read("new/place/a.php"), read("new/place/deep/b.php"), read("c.php"), read("old/a.php")], ["detail\n", "show\n", "detail\n", nil])
		XCTAssertEqual(doc.url?.stablePath, folder.appendingPathComponent("new/place/deep/b.php").stablePath)

		let saved = try XCTUnwrap(newest(kept)), root = ChangedFilesTree.nodes(saved.files, root: folder.stablePath)
		XCTAssertEqual(root.map(\.path), ["new", "c.php"])
		XCTAssertEqual([root[0].files.count, saved.whole(root[0].files).count, saved.whole(root[1].files).count], [2, 3, 1])
		XCTAssertNil(WorkspaceEditor.revert(change(saved), isRedo: false))
		XCTAssertEqual([read("old/a.php"), read("old/deep/b.php"), read("c.php"), read("new")], ["show\n", "show\n", "show\n", nil])
		XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("new").path))
		XCTAssertNil(WorkspaceEditor.revert(change(try XCTUnwrap(newest(kept))), isRedo: true))
		XCTAssertEqual([read("new/place/a.php"), read("c.php"), editor.rope.string], ["detail\n", "detail\n", "show\n"])
	}

	/// A file gets another name in a folder that moves too, there and back.
	func testRenamedFileInAMovedFolder() throws {
		try FileManager.default.createDirectory(at: folder.appendingPathComponent("Product"), withIntermediateDirectories: true)
		try write("Product/Product.php", "class Product")
		try write("Product/show.latte", "x")
		let doc = try FileDocument.load(folder.appendingPathComponent("Product/Product.php")), editor = EditorView(document: doc.text)
		var edit = rename(["Product/Product.php"], "Product", "Goods")
		edit.moves = [("Product", "Goods"), ("Product/Product.php", "Goods/Goods.php")].map { .init(from: folder.appendingPathComponent($0.0), to: folder.appendingPathComponent($0.1)) }
		XCTAssertEqual(edit.moved(folder.appendingPathComponent("Product/show.latte"))?.lastPathComponent, "show.latte")
		func names(_ name: String) -> [String]? { try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent(name).path).sorted() }
		XCTAssertNil(WorkspaceEditor.apply(edit, encoding: .utf16, title: "Rename"))
		XCTAssertEqual([names("Goods"), names("Product")], [["Goods.php", "show.latte"], nil])
		XCTAssertEqual([editor.rope.string, doc.url?.lastPathComponent], ["class Goods", "Goods.php"])
		XCTAssertNil(WorkspaceEditor.revert(try XCTUnwrap(WorkspaceEditor.done.last), isRedo: false))
		XCTAssertEqual([names("Goods"), names("Product")], [nil, ["Product.php", "show.latte"]])
		XCTAssertEqual([editor.rope.string, doc.url?.lastPathComponent], ["class Product", "Product.php"])
		XCTAssertNil(WorkspaceEditor.revert(try XCTUnwrap(WorkspaceEditor.undone.last), isRedo: true))
		XCTAssertEqual(names("Goods"), ["Goods.php", "show.latte"])
		XCTAssertNil(WorkspaceEditor.revert(try XCTUnwrap(WorkspaceEditor.done.last), isRedo: false))
		// The folder brings a file of that name, which must not be overwritten.
		try write("Product/Goods.php", "other")
		XCTAssertNotNil(WorkspaceEditor.apply(edit, encoding: .utf16, title: "Rename"))
		XCTAssertEqual([names("Goods"), names("Product")], [nil, ["Goods.php", "Product.php", "show.latte"]])
		XCTAssertEqual([read("Product/Goods.php"), editor.rope.string], ["other", "class Product"])
	}

	func testTreeOfChangedFiles() {
		func file(_ path: String, movedTo: String? = nil, isUndone: Bool = false) -> ChangeHistory.File {
			.init(origin: path, path: path, movedTo: movedTo, edits: [], before: "", after: "", isUndone: isUndone)
		}
		let roots = ChangedFilesTree.nodes([file("/p/b.php"), file("/p/app/x/B.php"), file("/p/app/a.latte", movedTo: "/p/app/x/a.latte", isUndone: true), file("/other/c.php")], root: "/p")
		XCTAssertEqual(roots.map(\.path), ["app", "other", "b.php"])
		XCTAssertEqual(roots[0].children[0].children.map(\.path), ["app/x/a.latte", "app/x/B.php"])
		XCTAssertEqual(roots[0].files.map(\.origin), ["/p/app/a.latte", "/p/app/x/B.php"])
		XCTAssertEqual(ChangedFilesTree.actions(for: roots[0].files, named: "app") { _, _ in }.count, 2)
		XCTAssertEqual(ChangedFilesTree.actions(for: roots[2].files, named: "b.php") { _, _ in }.count, 1)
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
