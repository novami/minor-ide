import XCTest
@testable import MinorIDE

final class ToolProcessTests: XCTestCase {
	/// Cancel ends a tool that ignores the request, long before its time limit.
	func testCancelKillsAToolThatIgnoresTheRequest() {
		let cancel = CancelToken()
		let started = Date()
		// `ready` comes once the signal is ignored.
		let output = ToolProcess.run("/bin/sh", ["-c", "trap '' TERM; echo ready; while :; do sleep 0.1; done"],
		                             environment: ["PATH": "/bin:/usr/bin"], timeout: 60, cancel: cancel, killCancelledAfter: 0.5,
		                             onOutput: { _ in cancel.cancel() })
		XCTAssertNotEqual(output?.status, 0)
		XCTAssertLessThan(Date().timeIntervalSince(started), 20)
		XCTAssertGreaterThan(Date().timeIntervalSince(started), 0.5)
	}
}
