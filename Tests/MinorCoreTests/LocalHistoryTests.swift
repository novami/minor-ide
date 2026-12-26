import Foundation
import XCTest
@testable import MinorIDE

final class LocalHistoryTests: XCTestCase {
	func testRecordsVersionsSkipsDuplicatesAndPrunes() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("LocalHistoryTests-\(UUID().uuidString)")
		defer { try? FileManager.default.removeItem(at: root) }
		let history = LocalHistory(root: root)
		let now = Date()
		try history.record(Data("one".utf8), for: "/p/a.php", date: now.addingTimeInterval(-20 * 86_400))
		try history.record(Data("two".utf8), for: "/p/a.php", date: now)
		try history.record(Data("two".utf8), for: "/p/a.php", date: now.addingTimeInterval(1))
		try history.record(Data("x".utf8), for: "/p/b.php", date: now)
		let versions = history.versions(of: "/p/a.php")
		XCTAssertEqual(versions.count, 2)
		try XCTAssertEqual(Data(contentsOf: versions[0].url), Data("two".utf8))
		XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: versions[0].url.path)[.posixPermissions] as? Int), 0o600)

		history.prune(now: now)
		XCTAssertEqual(history.versions(of: "/p/a.php").map(\.size), [3])
		XCTAssertEqual(history.versions(of: "/p/b.php").count, 1)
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
		history.prune(now: now)
		XCTAssertEqual(history.versions(of: "/p/src/a.php").map(\.label), ["before refactor"])
		let gone = history.deletedFiles(under: URL(fileURLWithPath: "/p"), exists: { $0 == "/p/src/b.php" })
		XCTAssertEqual(gone.map(\.path), ["/p/src/a.php"])
		history.setLabel(nil, for: history.versions(of: "/p/src/a.php")[0])
		history.prune(now: now)
		XCTAssertTrue(history.versions(of: "/p/src/a.php").isEmpty)
	}

	/// The oldest go first, whether a version or a change of several files. A named one stays.
	func testLimitRemovesTheOldest() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("LocalHistoryTests-\(UUID().uuidString)")
		defer { try? FileManager.default.removeItem(at: root) }
		let history = LocalHistory(root: root), changes = ChangeHistory(history), now = Date()
		func text(_ letter: String) -> String { String(repeating: letter, count: 10_000) }
		for (age, letter) in ["a", "b", "c", "d"].enumerated() { try history.record(Data(text(letter).utf8), for: "/p/a.php", date: now.addingTimeInterval(Double(age - 10) * 3600)) }
		history.setLabel("first", for: try XCTUnwrap(history.versions(of: "/p/a.php").last))
		let change = ChangeHistory.Change(id: UUID(), title: "x", date: now, files: [.init(origin: "/p/a.php", path: "/p/a.php", movedTo: nil, edits: [], before: text("e"), after: "", isUndone: false)])
		try changes.save(change)
		history.trim(to: 60_000)
		XCTAssertEqual(history.versions(of: "/p/a.php").count, 4)
		history.trim(to: 35_000)
		XCTAssertEqual(history.versions(of: "/p/a.php").map(\.label), [nil, "first"])
		XCTAssertEqual(changes.changes(of: URL(fileURLWithPath: "/p/a.php")).count, 1)
		history.trim(to: 0)
		XCTAssertEqual(history.versions(of: "/p/a.php").map(\.label), ["first"])
		XCTAssertEqual(changes.changes(of: URL(fileURLWithPath: "/p/a.php")).count, 0)

		XCTAssertEqual(try SettingsFile(json: Data(#"{"local_history_limit": 500}"#.utf8)).localHistoryLimit, 500)
		XCTAssertNil(try SettingsFile(json: Data(#"{"local_history_limit": -1}"#.utf8)).localHistoryLimit)
	}
}
