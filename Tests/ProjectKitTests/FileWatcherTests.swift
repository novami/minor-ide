import XCTest
@testable import MinorIDE

@MainActor
final class FileWatcherTests: XCTestCase {
	/// The system kept calling a watcher that was gone.
	func testReportsChangesOnlyWhileItLives() async throws {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Watcher-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let seen = expectation(description: "a change")
		seen.assertForOverFulfill = false
		var count = 0
		var watcher = FileWatcher(paths: [folder.path], latency: 0.05) { _ in
			count += 1
			seen.fulfill()
		}
		XCTAssertNotNil(watcher)
		try Data().write(to: folder.appendingPathComponent("a"))
		await fulfillment(of: [seen], timeout: 10)
		watcher = nil
		let before = count
		try Data().write(to: folder.appendingPathComponent("b"))
		try await Task.sleep(for: .milliseconds(600))
		XCTAssertEqual(count, before)
	}
}
