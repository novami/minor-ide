import XCTest
@testable import MinorIDE

/// Runs with a real Xdebug: set MINORIDE_XDEBUG_SO to its xdebug.so and MINORIDE_XDEBUG_PHP to a script
/// whose line 3 sits in a function `add($a, $b)` called as add(2, 3) on line 9. Skipped otherwise.
final class XdebugRealTests: XCTestCase {
	private final class Events: @unchecked Sendable {
		private let lock = NSLock()
		private var list: [DebugEvent] = []
		func add(_ event: DebugEvent) { lock.withLock { list.append(event) } }
		var all: [DebugEvent] { lock.withLock { list } }
		func count(_ match: (DebugEvent) -> Bool) -> Int { all.filter(match).count }
		func wait(_ what: String, _ match: (DebugEvent) -> Bool, count: Int = 1) async -> Bool {
			for _ in 0..<1000 {
				if self.count(match) >= count { return true }
				try? await Task.sleep(for: .milliseconds(10))
			}
			XCTFail("did not get \(what): \(all)")
			return false
		}
	}

	func testDebugsAScriptWithTheRealExtension() async throws {
		let env = ProcessInfo.processInfo.environment
		guard let extensionPath = env["MINORIDE_XDEBUG_SO"], let script = env["MINORIDE_XDEBUG_PHP"],
		      let php = ["/opt/homebrew/bin/php", "/usr/local/bin/php"].first(where: FileManager.default.isExecutableFile) else {
			throw XCTSkip("no Xdebug build given")
		}
		let file = URL(fileURLWithPath: script)
		let events = Events()
		let session = XdebugSession(port: 0, mappings: [], launch: { port in
			XdebugSession.Launch(executable: php, arguments: ["-dzend_extension=" + extensionPath, "-dxdebug.mode=debug",
			                                                   "-dxdebug.start_with_request=yes", "-dxdebug.client_host=127.0.0.1",
			                                                   "-dxdebug.client_port=\(port)", script],
			                     directory: file.deletingLastPathComponent(), environment: ["PATH": "/usr/bin:/bin"])
		}, onEvent: { events.add($0) })
		try await session.start(breakpoints: [file: [Breakpoint(line: 3, condition: "$a == 2")]])

		let stopped = await events.wait("the breakpoint", { if case .stopped = $0 { true } else { false } })
		guard stopped else { return session.stop() }
		let frames = try await session.stack(thread: 1)
		XCTAssertEqual(frames.map(\.function), ["add", "{main}"])
		XCTAssertEqual(frames.map(\.line), [3, 9])
		XCTAssertEqual(frames.first?.file?.resolvingSymlinksInPath().path, file.resolvingSymlinksInPath().path)

		let locals = try await session.variables(frame: 0)
		XCTAssertEqual(locals.prefix(2).map { "\($0.name)=\($0.value)" }, ["$a=2", "$b=3"])
		let top = try await session.variables(frame: 1)
		let list = try XCTUnwrap(top.first { $0.name == "$list" })
		XCTAssertEqual(list.value, "array(2)")
		let items = try await session.variables(reference: list.reference)
		XCTAssertEqual(items.map(\.name), ["x", "y"])
		let inner = try await session.variables(reference: try XCTUnwrap(items.last).reference)
		XCTAssertEqual(inner.map(\.value), ["1", "2", "3"])
		let object = try XCTUnwrap(top.first { $0.name == "$o" })
		XCTAssertEqual(object.value, "stdClass")
		let properties = try await session.variables(reference: object.reference)
		XCTAssertEqual(properties.map(\.value), ["\"Ann\""])

		let evaluated = try await session.evaluate("$a + $b", frame: 0)
		XCTAssertEqual(evaluated.value, "5")
		let outer = try await session.evaluate("$list['x']", frame: 1)
		XCTAssertEqual(outer.value, "1")
		do {
			_ = try await session.evaluate("count($list)", frame: 1)
			XCTFail("a call was run in an outer frame")
		} catch {}
		do {
			_ = try await session.evaluate("$nope->x(", frame: 0)
			XCTFail("a syntax error was accepted")
		} catch {}

		try await session.step(.over, thread: 1)
		let second = await events.wait("the step", { if case .stopped = $0 { true } else { false } }, count: 2)
		guard second else { return session.stop() }
		let after = try await session.stack(thread: 1)
		XCTAssertEqual(after.first?.line, 4)
		try await session.step(.resume, thread: 1)
		_ = await events.wait("the end", { if case .ended = $0 { true } else { false } })
		let output = events.all.compactMap { event -> String? in if case .output(let text) = event { text } else { nil } }.joined()
		XCTAssertTrue(output.contains("done 5"), output)
		XCTAssertTrue(events.all.contains(.ended(exitCode: 0)), "\(events.all)")
	}

	/// A script started by something else connects to the listening session, which waits for the next one.
	func testListeningSessionTakesAScriptThatConnects() async throws {
		let env = ProcessInfo.processInfo.environment
		guard let extensionPath = env["MINORIDE_XDEBUG_SO"], let script = env["MINORIDE_XDEBUG_PHP"],
		      let php = ["/opt/homebrew/bin/php", "/usr/local/bin/php"].first(where: FileManager.default.isExecutableFile) else {
			throw XCTSkip("no Xdebug build given")
		}
		let file = URL(fileURLWithPath: script)
		let events = Events()
		let session = XdebugSession(port: 0, mappings: []) { events.add($0) }
		try await session.start(breakpoints: [file: [Breakpoint(line: 4)]])
		let port = session.listeningPort
		for round in 1...2 {
			let process = Process()
			process.executableURL = URL(fileURLWithPath: php)
			process.arguments = ["-dzend_extension=" + extensionPath, "-dxdebug.mode=debug", "-dxdebug.start_with_request=yes",
			                     "-dxdebug.client_host=127.0.0.1", "-dxdebug.client_port=\(port)", script]
			process.standardOutput = FileHandle.nullDevice
			try process.run()
			let hit = await events.wait("stop \(round)", { if case .stopped = $0 { true } else { false } }, count: round)
			guard hit else { return session.stop() }
			try await session.step(.resume, thread: 1)
			// Waiting at the start, and again after each script.
			_ = await events.wait("waiting \(round)", { $0 == .waiting(port: port) }, count: round + 1)
			process.waitUntilExit()
			XCTAssertEqual(process.terminationStatus, 0)
		}
		session.stop()
	}
}
