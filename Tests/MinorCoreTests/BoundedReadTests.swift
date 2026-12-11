import Foundation
import XCTest
@testable import MinorIDE

final class BoundedReadTests: XCTestCase {
	func testReadsRegularFileWithinLimitOnly() throws {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bounded-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }
		let file = dir.appendingPathComponent("a.txt")
		try "hello".write(to: file, atomically: true, encoding: .utf8)
		XCTAssertEqual(BoundedRead.text(file), "hello")
		XCTAssertNil(BoundedRead.data(file, limit: 4))
		XCTAssertEqual(BoundedRead.head(file, count: 4), Data("hell".utf8))
		XCTAssertEqual(BoundedRead.head(file, count: 16), Data("hello".utf8))
		XCTAssertNil(BoundedRead.data(dir.appendingPathComponent("missing")))
	}

	func testRefusesDevicesAndFIFOs() throws {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bounded-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }
		let link = dir.appendingPathComponent(".gitignore")
		try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/dev/zero")
		XCTAssertNil(BoundedRead.data(link))
		XCTAssertFalse(BoundedRead.isRegularFile(link))
		let fifo = dir.appendingPathComponent("fifo")
		XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
		XCTAssertNil(BoundedRead.data(fifo))
		XCTAssertNil(BoundedRead.head(fifo, count: 16))
		XCTAssertNil(BoundedRead.head(link, count: 16))
	}

	/// A copy another process swapped for a link, or whose folder it replaced, is not read.
	func testReadsByNameOnlyWithoutLinksInTheSameFolder() throws {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bounded-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }
		let secret = dir.appendingPathComponent("secret")
		try "key".write(to: secret, atomically: true, encoding: .utf8)
		let folder = dir.appendingPathComponent("copy")
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		let id = try XCTUnwrap(BoundedRead.folderID(folder))
		try "fixed".write(to: folder.appendingPathComponent("a.php"), atomically: true, encoding: .utf8)
		XCTAssertEqual(BoundedRead.data(named: "a.php", in: folder, id: id, limit: 100), Data("fixed".utf8))
		try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("b.php").path, withDestinationPath: secret.path)
		XCTAssertNil(BoundedRead.data(named: "b.php", in: folder, id: id, limit: 100))
		try FileManager.default.removeItem(at: folder)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		try "other".write(to: folder.appendingPathComponent("a.php"), atomically: true, encoding: .utf8)
		XCTAssertNil(BoundedRead.data(named: "a.php", in: folder, id: id, limit: 100))
	}

	/// A project's settings file that is a FIFO or a link to a device is ignored, not waited for.
	func testProjectSettingsFileOfAnotherTypeIsIgnored() throws {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bounded-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }
		let fifo = dir.appendingPathComponent("settings.json")
		XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
		XCTAssertNil(SettingsFile.load(fifo))
		let link = dir.appendingPathComponent("zero.json")
		try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/dev/zero")
		XCTAssertNil(SettingsFile.load(link))
	}
}
