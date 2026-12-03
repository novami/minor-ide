import XCTest
@testable import MinorIDE

/// The project's debugger and its panel against a real Delve. Skipped without
/// `TEST_RUNNER_MINORIDE_DELVE`.
@MainActor
final class DebuggerTests: XCTestCase {
	func testStopsWatchesAndGoroutines() async throws {
		try XCTSkipUnless(ProcessInfo.processInfo.environment["MINORIDE_DELVE"]?.isEmpty == false, "No Delve configured")
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("debugger-" + UUID().uuidString)
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		let main = root.appendingPathComponent("main.go")
		try Data("module example\n\ngo 1.22\n".utf8).write(to: root.appendingPathComponent("go.mod"))
		try Data("""
		package main

		func main() {
			done := make(chan bool)
			go func() { <-done }()
			x := 41
			println(x)
			done <- true
		}
		""".utf8).write(to: main)
		let breakpoints = BreakpointStore(project: root), watches = WatchStore(project: root)
		breakpoints.set([Breakpoint(line: 6, condition: "x > 40")], of: main)
		watches.set(["x + 1"])
		let trust = ProjectTrust(storeURL: root.appendingPathComponent("trust.json"))
		try trust.setTrusted(true, root)
		let project = Project(root: root, trust: trust)
		defer {
			project.close()
			breakpoints.set([], of: main)
			watches.set([])
			try? FileManager.default.removeItem(at: root)
		}
		let debugger = Debugger(project: project)
		// The panel follows every change.
		let panel = DebugPanel(debugger: debugger)
		defer {
			debugger.stop()
			withExtendedLifetime(panel) {}
		}
		var output = ""
		let shown = debugger.onOutput
		debugger.onOutput = { output += $0; shown?($0) }

		func wait(_ what: String, _ condition: () -> Bool) async throws {
			let deadline = Date().addingTimeInterval(60)
			while !condition() {
				guard Date() < deadline else { return XCTFail("\(what): \(debugger.status) \(output)") }
				try await Task.sleep(for: .milliseconds(50))
			}
		}

		debugger.start(try XCTUnwrap(DebugTarget(file: main, tests: false)))
		try await wait("watch") { debugger.watchValues.first?.value == "42" && debugger.goroutines.count > 1 }
		debugger.addWatch("x * 2")
		try await wait("added watch") { debugger.watchValues.last?.value == "82" }
		debugger.removeWatch(at: 0)
		try await wait("removed watch") { debugger.watchValues.map(\.value) == ["82"] }
		guard case .paused(let stopped) = debugger.state else { return XCTFail(debugger.status) }
		let other = try XCTUnwrap(debugger.goroutines.first { $0.id != stopped })
		debugger.select(goroutine: other.id)
		try await wait("other goroutine") { !debugger.frames.isEmpty }
		XCTAssertEqual(debugger.state, .paused(thread: other.id))
		debugger.select(goroutine: stopped)
		try await wait("back") { debugger.watchValues.first?.value == "82" }
		debugger.step(.resume)
		try await wait("end") { debugger.state == .idle }
		XCTAssertTrue(output.contains("41"), output)
	}
}
