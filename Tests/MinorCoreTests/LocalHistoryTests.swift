import Foundation
import XCTest
@testable import MinorIDE

final class LocalHistoryTests: XCTestCase {
	func testRecordsVersionsAndSkipsDuplicates() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("LocalHistoryTests-\(UUID().uuidString)")
		defer { try? FileManager.default.removeItem(at: root) }
		let history = LocalHistory(root: root)
		let now = Date()
		try history.record(Data("one".utf8), for: "/p/a.php", date: now.addingTimeInterval(-20 * 86_400))
		try history.record(Data("two".utf8), for: "/p/a.php", date: now)
		try history.record(Data("two".utf8), for: "/p/a.php", date: now.addingTimeInterval(1))
		XCTAssertFalse(history.hasVersions(of: "/p/b.php"))
		try history.record(Data("x".utf8), for: "/p/b.php", date: now)
		XCTAssertTrue(history.hasVersions(of: "/p/b.php"))
		let versions = history.versions(of: "/p/a.php")
		XCTAssertEqual(versions.count, 2)
		try XCTAssertEqual(Data(contentsOf: versions[0].url), Data("two".utf8))
		XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: versions[0].url.path)[.posixPermissions] as? Int), 0o600)
	}

	func testNamedVersionsStayAndDeletedFilesAreListed() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("LocalHistoryTests-\(UUID().uuidString)")
		defer { try? FileManager.default.removeItem(at: root) }
		let history = LocalHistory(root: root)
		let now = Date()
		try history.record(Data("old".utf8), for: "/p/src/a.php", date: now.addingTimeInterval(-30 * 86_400))
		try history.record(Data("x".utf8), for: "/p/src/b.php", date: now)
		try history.record(Data("y".utf8), for: "/q/c.php", date: now)
		history.setLabel("  before refactor ", for: history.versions(of: "/p/src/a.php")[0])
		history.trim(to: 0)
		XCTAssertFalse(history.hasVersions(of: "/q/c.php"))
		XCTAssertEqual(history.versions(of: "/p/src/a.php").map(\.label), ["before refactor"])
		let gone = history.deletedFiles(under: URL(fileURLWithPath: "/p"), exists: { $0 == "/p/src/b.php" })
		XCTAssertEqual(gone.map(\.path), ["/p/src/a.php"])
		history.setLabel(nil, for: history.versions(of: "/p/src/a.php")[0])
		history.trim(to: 0)
		// Nothing is left of files without versions.
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
		XCTAssertEqual(history.size(), 0)
	}

	/// However old and many they are, the oldest go first when the limit is reached, whether a version or a change of several files. A named one stays.
	func testLimitRemovesTheOldest() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("LocalHistoryTests-\(UUID().uuidString)")
		defer { try? FileManager.default.removeItem(at: root) }
		let history = LocalHistory(root: root), changes = ChangeHistory(history), now = Date()
		func text(_ letter: String) -> String { String(repeating: letter, count: 10_000) }
		for (age, letter) in ["a", "b", "c", "d"].enumerated() { try history.record(Data(text(letter).utf8), for: "/p/a.php", date: now.addingTimeInterval(Double(age - 10) * 86_400 * 30)) }
		history.setLabel("first", for: try XCTUnwrap(history.versions(of: "/p/a.php").last))
		let change = ChangeHistory.Change(id: UUID(), title: "x", date: now, files: [.init(origin: "/p/a.php", path: "/p/a.php", movedTo: nil, edits: [], before: text("e"), after: "", isUndone: false)])
		try changes.save(change)
		// Four versions, a name, the path and the change, in blocks of the disk.
		let size = history.size()
		XCTAssertGreaterThan(size, 50_000)
		history.trim(to: size)
		XCTAssertEqual(history.versions(of: "/p/a.php").count, 4)
		history.trim(to: size - 20_000)
		XCTAssertEqual(history.versions(of: "/p/a.php").map(\.label), [nil, "first"])
		XCTAssertEqual(changes.changes(of: URL(fileURLWithPath: "/p/a.php")).count, 1)
		history.trim(to: 0)
		XCTAssertEqual(history.versions(of: "/p/a.php").map(\.label), ["first"])
		XCTAssertEqual(changes.changes(of: URL(fileURLWithPath: "/p/a.php")).count, 0)

		XCTAssertEqual(try SettingsFile(json: Data(#"{"local_history_limit": 500}"#.utf8)).localHistoryLimit, 500)
		XCTAssertNil(try SettingsFile(json: Data(#"{"local_history_limit": -1}"#.utf8)).localHistoryLimit)
	}
}
