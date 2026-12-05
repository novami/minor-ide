import XCTest
@testable import MinorIDE

final class FolderDiffTests: XCTestCase {
	func testFindsChangedAndOneSidedFiles() throws {
		let base = FileManager.default.temporaryDirectory.appendingPathComponent("folderdiff-\(UUID().uuidString)")
		defer { try? FileManager.default.removeItem(at: base) }
		let a = base.appendingPathComponent("a"), b = base.appendingPathComponent("b")
		func write(_ root: URL, _ path: String, _ text: String) throws {
			let url = root.appendingPathComponent(path)
			try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
			try text.write(to: url, atomically: true, encoding: .utf8)
		}
		try write(a, "same.txt", "x"); try write(b, "same.txt", "x")
		try write(a, "src/changed.php", "1"); try write(b, "src/changed.php", "2")
		try write(a, "old/gone.txt", "x")
		try write(b, "new.txt", "x")
		try write(a, "node_modules/skip.js", "x")
		let diff = FolderDiff.compare(old: a, new: b)
		XCTAssertEqual(diff.items, [
			FolderDiff.Item(path: "new.txt", status: .onlyNew),
			FolderDiff.Item(path: "old/gone.txt", status: .onlyOld),
			FolderDiff.Item(path: "src/changed.php", status: .different)
		])
		XCTAssertFalse(diff.truncated)
	}
}
