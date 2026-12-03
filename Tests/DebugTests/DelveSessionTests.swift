import XCTest
@testable import MinorIDE

/// Against a real Delve. Skipped unless `TEST_RUNNER_MINORIDE_DELVE` is the path of `dlv`.
nonisolated final class DelveSessionTests: XCTestCase {
	nonisolated(unsafe) private var root: URL!

	override func setUpWithError() throws {
		root = FileManager.default.temporaryDirectory.appendingPathComponent("debug-" + UUID().uuidString)
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
	}

	override func tearDownWithError() throws {
		try FileManager.default.removeItem(at: root)
	}

	func testTargets() {
		let file = root.appendingPathComponent("main.go"), test = root.appendingPathComponent("main_test.go")
		XCTAssertEqual(DebugTarget(file: file, tests: false)?.mode, .program)
		XCTAssertNil(DebugTarget(file: test, tests: false))
		XCTAssertEqual(DebugTarget(file: test, tests: true)?.mode, .tests)
		XCTAssertNil(DebugTarget(file: root.appendingPathComponent("a.php"), tests: true))
	}

	func testBreakpointVariablesStepAndEnd() async throws {
		let delve = ProcessInfo.processInfo.environment["MINORIDE_DELVE"] ?? ""
		try XCTSkipUnless(!delve.isEmpty, "No Delve configured")
		try Data("module example\n\ngo 1.22\n".utf8).write(to: root.appendingPathComponent("go.mod"))
		let main = root.appendingPathComponent("main.go")
		try Data("""
		package main

		import "fmt"

		func main() {
			list := []int{1, 2}
			fmt.Println("sum", list[0]+list[1])
		}
		""".utf8).write(to: main)
		var environment = ProcessInfo.processInfo.environment
		environment["PATH"] = "/opt/homebrew/bin:/usr/local/go/bin:/usr/bin:/bin"
		let (events, continuation) = AsyncStream.makeStream(of: DelveSession.Event.self)
		let session = try DelveSession(delve: delve, environment: environment,
		                               target: try XCTUnwrap(DebugTarget(file: main, tests: false))) { continuation.yield($0) }
		defer { session.stop() }
		let rejected = try await session.start(breakpoints: [main: [Breakpoint(line: 7), Breakpoint(line: 2)]])
		XCTAssertEqual(rejected[main]?.map(\.line), [2])
		var iterator = events.makeAsyncIterator()
		var output = ""
		func next() async -> DelveSession.Event? {
			while let event = await iterator.next(isolation: #isolation) {
				guard case .output(let text) = event else { return event }
				output += text
			}
			return nil
		}
		guard case .stopped(let thread, "breakpoint", _) = await next() else { return XCTFail(output) }
		let frames = try await session.stack(thread: thread)
		XCTAssertEqual(frames.first?.line, 7)
		XCTAssertEqual(frames.first?.file?.lastPathComponent, "main.go")
		let variables = try await session.variables(frame: try XCTUnwrap(frames.first).id)
		let list = try XCTUnwrap(variables.first { $0.name == "list" })
		let items = try await session.variables(reference: list.reference)
		XCTAssertEqual(items.map(\.value), ["1", "2"])
		try await session.step(.over, thread: thread)
		guard case .stopped(_, "step", _) = await next() else { return XCTFail(output) }
		try await session.step(.resume, thread: thread)
		let end = await next()
		XCTAssertEqual(end, .ended(exitCode: 0))
		XCTAssertTrue(output.contains("sum 3"), output)
	}

	func testBreakpointSetWhileRunningPanicAndStop() async throws {
		let delve = ProcessInfo.processInfo.environment["MINORIDE_DELVE"] ?? ""
		try XCTSkipUnless(!delve.isEmpty, "No Delve configured")
		try Data("module example\n\ngo 1.22\n".utf8).write(to: root.appendingPathComponent("go.mod"))
		let main = root.appendingPathComponent("main.go")
		try Data("""
		package main

		import "time"

		func main() {
			var p *int
			for i := 0; ; i++ {
				time.Sleep(20 * time.Millisecond)
				if i == 100 {
					println(*p)
				}
			}
		}
		""".utf8).write(to: main)
		var environment = ProcessInfo.processInfo.environment
		environment["PATH"] = "/opt/homebrew/bin:/usr/local/go/bin:/usr/bin:/bin"
		let (events, continuation) = AsyncStream.makeStream(of: DelveSession.Event.self)
		let session = try DelveSession(delve: delve, environment: environment,
		                               target: try XCTUnwrap(DebugTarget(file: main, tests: false))) { continuation.yield($0) }
		defer { session.stop() }
		_ = try await session.start(breakpoints: [:])
		var iterator = events.makeAsyncIterator()
		func next() async -> DelveSession.Event? {
			while let event = await iterator.next(isolation: #isolation) {
				if case .output = event { continue }
				return event
			}
			return nil
		}
		let rejected = try await session.setBreakpoints(main, [Breakpoint(line: 8)])
		XCTAssertEqual(rejected, [])
		guard case .stopped(let thread, "breakpoint", _) = await next() else { return XCTFail("no stop") }
		_ = try await session.setBreakpoints(main, [])
		try await session.step(.resume, thread: thread)
		guard case .stopped(_, "exception", _) = await next() else { return XCTFail("no panic") }
		session.stop()
		guard case .ended = await next() else { return XCTFail("no end") }
	}

	func testConditionExpressionsGoroutinesAndSingleTest() async throws {
		let delve = ProcessInfo.processInfo.environment["MINORIDE_DELVE"] ?? ""
		try XCTSkipUnless(!delve.isEmpty, "No Delve configured")
		try Data("module example\n\ngo 1.22\n".utf8).write(to: root.appendingPathComponent("go.mod"))
		let test = root.appendingPathComponent("main_test.go")
		try Data("""
		package main

		import "testing"

		func TestOther(t *testing.T) { t.Fatal("not selected") }

		func TestSum(t *testing.T) {
			done := make(chan bool)
			go func() { <-done }()
			sum := 0
			for i := range 5 {
				sum += i
			}
			done <- true
		}
		""".utf8).write(to: test)
		var environment = ProcessInfo.processInfo.environment
		environment["PATH"] = "/opt/homebrew/bin:/usr/local/go/bin:/usr/bin:/bin"
		let (events, continuation) = AsyncStream.makeStream(of: DelveSession.Event.self)
		let session = try DelveSession(delve: delve, environment: environment,
		                               target: try XCTUnwrap(DebugTarget.test(in: String(contentsOf: test, encoding: .utf8), line: 6,
		                                                                       file: test))) { continuation.yield($0) }
		defer { session.stop() }
		let rejected = try await session.start(breakpoints: [test: [Breakpoint(line: 12, condition: "i == 3"),
		                                                          Breakpoint(line: 14, condition: "nothing > 1")]])
		XCTAssertEqual(rejected, [:])
		var iterator = events.makeAsyncIterator()
		var output = ""
		func next() async -> DelveSession.Event? {
			while let event = await iterator.next(isolation: #isolation) {
				guard case .output(let text) = event else { return event }
				output += text
			}
			return nil
		}
		guard case .stopped(let thread, "breakpoint", _) = await next() else { return XCTFail(output) }
		let frames = try await session.stack(thread: thread)
		let frame = try XCTUnwrap(frames.first).id
		let sum = try await session.evaluate("sum + i", frame: frame)
		XCTAssertEqual(sum.value, "6")
		for expression in ["missing", "call t.Name()"] {
			do {
				_ = try await session.evaluate(expression, frame: frame)
				XCTFail(expression)
			} catch {
				XCTAssertTrue(error is DAPError)
			}
		}
		let goroutines = try await session.goroutines()
		XCTAssertTrue(goroutines.contains { $0.id == thread })
		XCTAssertGreaterThan(goroutines.count, 1)
		try await session.step(.resume, thread: thread)
		guard case .stopped(let failed, "exception", let message?) = await next() else { return XCTFail(output) }
		XCTAssertTrue(DelveSession.isConditionError(message), message)
		try await session.step(.resume, thread: failed)
		let end = await next()
		XCTAssertEqual(end, .ended(exitCode: 0), output)
		XCTAssertFalse(output.contains("not selected"), output)
	}

	func testBuildErrorsAreReported() async throws {
		let delve = ProcessInfo.processInfo.environment["MINORIDE_DELVE"] ?? ""
		try XCTSkipUnless(!delve.isEmpty, "No Delve configured")
		try Data("module example\n\ngo 1.22\n".utf8).write(to: root.appendingPathComponent("go.mod"))
		let main = root.appendingPathComponent("main.go")
		try Data("package main\n\nfunc main() { missing() }\n".utf8).write(to: main)
		var environment = ProcessInfo.processInfo.environment
		environment["PATH"] = "/opt/homebrew/bin:/usr/local/go/bin:/usr/bin:/bin"
		let (events, continuation) = AsyncStream.makeStream(of: DelveSession.Event.self)
		let session = try DelveSession(delve: delve, environment: environment,
		                               target: try XCTUnwrap(DebugTarget(file: main, tests: false))) { continuation.yield($0) }
		do {
			_ = try await session.start(breakpoints: [:])
			XCTFail("started")
		} catch {
			XCTAssertTrue(error is DAPError)
		}
		session.stop()
		var output = ""
		for await event in events {
			if case .output(let text) = event { output += text }
			if case .ended = event { break }
		}
		XCTAssertTrue(output.contains("undefined: missing"), output)
	}
}
