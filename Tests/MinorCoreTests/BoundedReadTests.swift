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
