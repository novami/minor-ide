import XCTest
@testable import MinorIDE

final class FramingTests: XCTestCase {
	func testMalformedHeadersAreSkipped() {
		let incoming = Pipe(), outgoing = Pipe()
		let client = JSONRPCClient(reading: incoming.fileHandleForReading, writing: outgoing.fileHandleForWriting)
		let arrived = expectation(description: "notification")
		client.onNotification = { method, _ in if method == "ok" { arrived.fulfill() } }
		let body = #"{"jsonrpc":"2.0","method":"ok"}"#
		let text = "Content-Length: -5\r\n\r\nContent-Length:\r\n\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
		incoming.fileHandleForWriting.write(Data(text.utf8))
		wait(for: [arrived], timeout: 5)
	}

	func testOversizedMessageEndsTheConnection() {
		let incoming = Pipe(), outgoing = Pipe()
		let client = JSONRPCClient(reading: incoming.fileHandleForReading, writing: outgoing.fileHandleForWriting)
		let ended = expectation(description: "exit")
		client.onExit = { ended.fulfill() }
		incoming.fileHandleForWriting.write(Data("Content-Length: 999999999999\r\n\r\n".utf8))
		wait(for: [ended], timeout: 5)
	}
}
