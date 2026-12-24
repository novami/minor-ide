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

	/// A caught exception, a changed value in both frames and `xdebug_break()`.
	func testStopsOnExceptionsAndChangesValues() async throws {
		let env = ProcessInfo.processInfo.environment
		guard let extensionPath = env["MINORIDE_XDEBUG_SO"],
		      let php = ["/opt/homebrew/bin/php", "/usr/local/bin/php"].first(where: FileManager.default.isExecutableFile) else {
			throw XCTSkip("no Xdebug build given")
		}
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let script = folder.appendingPathComponent("a.php")
		try Data("""
		<?php
		class Box { private int $n = 1; public readonly int $r; function __construct() { $this->r = 1; }
		function f(array $list) { echo $undefined;
		throw new LogicException('no'); } }
		$out = 'x'; $box = new Box;
		try { $box->f(['k' => 1]); } catch (LogicException) {}
		xdebug_break();
		echo "out=$out";
		""".utf8).write(to: script)
		let events = Events()
		let session = XdebugSession(port: 0, mappings: [], stopsOnExceptions: true, launch: { port in
			XdebugSession.Launch(executable: php, arguments: ["-dzend_extension=" + extensionPath, "-dxdebug.mode=debug",
			                                                   "-dxdebug.start_with_request=yes", "-dxdebug.client_host=127.0.0.1",
			                                                   "-dxdebug.client_port=\(port)", script.path],
			                     directory: folder, environment: ["PATH": "/usr/bin:/bin"])
		}, onEvent: { events.add($0) })
		try await session.start(breakpoints: [:])
		defer { session.stop() }
		// The warning about `$undefined` before it does not stop.
		guard await events.wait("the exception", { if case .stopped = $0 { true } else { false } }) else { return }
		XCTAssertTrue(events.all.contains(.stopped(thread: 1, reason: "exception", message: "LogicException: no")), "\(events.all)")

		let inner = try await session.variables(frame: 0)
		let list = try XCTUnwrap(inner.first { $0.name == "$list" })
		let items = try await session.variables(reference: list.reference)
		let item = try XCTUnwrap(items.first?.target)
		try await session.setValue("[1, 2]", of: item)
		let changed = try await session.variables(reference: list.reference)
		XCTAssertEqual(changed.first?.value, "array(2)")
		let this = try XCTUnwrap(inner.first { $0.name == "$this" })
		XCTAssertNil(this.target)
		let properties = try await session.variables(reference: this.reference)
		try await session.setValue("5", of: try XCTUnwrap(properties.first { $0.name == "n" }?.target))
		for (name, value) in [("n", "'text'"), ("n", "5 +"), ("r", "2")] {
			do {
				try await session.setValue(value, of: try XCTUnwrap(properties.first { $0.name == name }?.target))
				XCTFail("\(name) = \(value) was taken")
			} catch is XdebugSession.Failure {}
		}
		let outer = try await session.variables(frame: 1)
		let out = try XCTUnwrap(outer.first { $0.name == "$out" }?.target)
		XCTAssertEqual(out.literal, "'x'")
		try await session.setValue("'changed'", of: out)

		try await session.step(.resume, thread: 1)
		guard await events.wait("xdebug_break()", { if case .stopped = $0 { true } else { false } }, count: 2) else { return }
		try await session.step(.resume, thread: 1)
		_ = await events.wait("the end", { if case .ended = $0 { true } else { false } })
		let output = events.all.compactMap { event -> String? in if case .output(let text) = event { text } else { nil } }.joined()
		XCTAssertTrue(output.contains("out=changed"), output)
	}

	func testLogsWithoutStopping() async throws {
		let env = ProcessInfo.processInfo.environment
		guard let extensionPath = env["MINORIDE_XDEBUG_SO"], let script = env["MINORIDE_XDEBUG_PHP"],
		      let php = ["/opt/homebrew/bin/php", "/usr/local/bin/php"].first(where: FileManager.default.isExecutableFile) else {
			throw XCTSkip("no Xdebug build given")
		}
		let file = URL(fileURLWithPath: script), events = Events()
		let session = XdebugSession(port: 0, mappings: [], launch: { port in
			XdebugSession.Launch(executable: php, arguments: ["-dzend_extension=" + extensionPath, "-dxdebug.mode=debug", "-dxdebug.start_with_request=yes",
			                                                   "-dxdebug.client_host=127.0.0.1", "-dxdebug.client_port=\(port)", script],
			                     directory: file.deletingLastPathComponent(), environment: ["PATH": "/usr/bin:/bin"])
		}, onEvent: { events.add($0) })
		try await session.start(breakpoints: [file: [Breakpoint(line: 3, log: "sum {$a + $b}, {$missing}")]])
		_ = await events.wait("the end", { if case .ended = $0 { true } else { false } })
		XCTAssertEqual(events.count { if case .stopped = $0 { true } else { false } }, 0)
		let output = events.all.compactMap { event -> String? in if case .output(let text) = event { text } else { nil } }.joined()
		XCTAssertTrue(output.contains(file.lastPathComponent + ":3  sum 5, "), output)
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
			// `waitUntilExit` could miss the end here, the test may continue in another thread than `run`.
			for _ in 0..<500 where process.isRunning { try await Task.sleep(for: .milliseconds(10)) }
			guard !process.isRunning else { return XCTFail("the script did not end") }
			XCTAssertEqual(process.terminationStatus, 0)
		}
		session.stop()
	}
}
