import XCTest
@testable import MinorIDE

final class TemporaryFilesTests: XCTestCase {
	private var root: URL!

	override func setUpWithError() throws {
		root = TemporaryFiles.url()
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
	}

	override func tearDownWithError() throws {
		try FileManager.default.removeItem(at: root)
	}

	func testSweepRemovesOnlyLeftoversOfEndedProcesses() throws {
		let running = TemporaryFiles.url(in: root).lastPathComponent
		// Above the largest process number of macOS.
		for name in ["mi-999999-left", running, "mi-1-launchd", "mi-x-other", "notes"] {
			try FileManager.default.createDirectory(at: root.appendingPathComponent(name + "/inside"),
			                                        withIntermediateDirectories: true)
		}
		TemporaryFiles.sweep(root)
		XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)),
		               [running, "mi-1-launchd", "mi-x-other", "notes"])
	}

	func testStubPruneKeepsRecentlyUsed() throws {
		let old = root.appendingPathComponent("old.php"), used = root.appendingPathComponent("used.php")
		for file in [old, used] { try Data().write(to: file) }
		let long = Date(timeIntervalSinceNow: -Double(PHPStubs.keepDays + 1) * 86_400)
		try FileManager.default.setAttributes([.modificationDate: long], ofItemAtPath: old.path)
		PHPStubs.prune(cache: root)
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["used.php"])
	}
}
