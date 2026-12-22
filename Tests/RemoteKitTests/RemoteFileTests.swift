import XCTest
@testable import MinorIDE

final class RemoteFileTests: XCTestCase {
	private var folder: URL!

	override func setUpWithError() throws {
		folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-" + UUID().uuidString)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
	}

	override func tearDown() { try? FileManager.default.removeItem(at: folder) }

	/// Runs the command of an upload in the shells a server may have.
	private func write(_ path: String, _ data: Data, expecting: Data?, sent: Data? = nil, shell: String) -> Int32? {
		let command = RemoteLink.writeCommand(path, data, expecting: expecting)
		return ToolProcess.run(shell, ["-c", command], environment: ["PATH": "/usr/bin:/bin", "TMPDIR": folder.path], input: sent ?? data, timeout: 20)?.status
	}

	func testUploadOnlyReplacesWhatWasExpected() throws {
		for shell in ["/bin/sh", "/bin/dash"] {
			let file = folder.appendingPathComponent("it's \(shell.count).php")
			let old = Data("<?php // starý\n".utf8), new = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
			try old.write(to: file)
			try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
			XCTAssertEqual(write(file.path, new, expecting: Data("else".utf8), shell: shell), 9)
			XCTAssertEqual(write(file.path, new, expecting: nil, shell: shell), 9)
			// The connection broke in the middle.
			XCTAssertEqual(write(file.path, new, expecting: old, sent: new.prefix(500), shell: shell), 1)
			XCTAssertEqual(try Data(contentsOf: file), old)
			XCTAssertEqual(write(file.path, new, expecting: old, shell: shell), 0)
			XCTAssertEqual(try Data(contentsOf: file), new)
			XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o640)
			XCTAssertEqual(write(file.path, Data(), expecting: new, shell: shell), 0)
			XCTAssertEqual(try Data(contentsOf: file), Data())
			let made = folder.appendingPathComponent("new \(shell.count)/deep/a.txt")
			XCTAssertEqual(write(made.path, old, expecting: old, shell: shell), 9)
			XCTAssertEqual(write(made.path, old, expecting: nil, shell: shell), 0)
			XCTAssertEqual(try Data(contentsOf: made), old)
		}
		// No temporary file is left.
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("tmp") }, [])
	}

	func testCopyKeepsChangesUntilUploaded() throws {
		let copy = RemoteCopy(server: UUID(), path: "/var/www/index.php", project: "/p")
		defer { copy.remove() }
		try copy.store(Data("a".utf8))
		XCTAssertEqual(copy.file.lastPathComponent, "index.php")
		XCTAssertEqual(RemoteCopy(at: copy.file), copy)
		XCTAssertNil(RemoteCopy(at: folder.appendingPathComponent("index.php")))
		XCTAssertFalse(copy.hasChanges)
		try Data("b".utf8).write(to: copy.file)
		XCTAssertTrue(copy.hasChanges)
		try copy.setBase(Data("b".utf8))
		XCTAssertFalse(copy.hasChanges)
		// The path comes from the server.
		XCTAssertThrowsError(try RemoteCopy(server: UUID(), path: "/var/www/..", project: "/p").store(Data()))
	}
}
