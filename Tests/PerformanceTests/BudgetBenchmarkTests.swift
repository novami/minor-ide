import AppKit
import XCTest
@testable import MinorIDE

/// The performance budgets of CONTRIBUTING.md, measured in a Release build on reference
/// hardware. Skipped elsewhere (Debug and CI timings say nothing about them):
///
///     TEST_RUNNER_MINORIDE_BENCHMARK=1 xcodebuild test -scheme MinorIDE -configuration Release \
///       -destination 'platform=macOS,arch=arm64' ENABLE_TESTABILITY=YES ENABLE_HARDENED_RUNTIME=NO \
///       -only-testing:MinorIDETests/BudgetBenchmarkTests -parallel-testing-enabled NO
///
/// Idle memory is read from a second instance of the application with a home folder of its
/// own, because the test host is not an idle application.
@MainActor
final class BudgetBenchmarkTests: XCTestCase {
	private var folder: URL!
	/// Stays open: closing the last window would quit the test host.
	private static let keeper: NSWindow = {
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
		window.isReleasedWhenClosed = false
		return window
	}()

	override func setUp() async throws {
		try XCTSkipUnless(ProcessInfo.processInfo.environment["MINORIDE_BENCHMARK"] == "1", "Benchmarks are not requested")
		folder = FileManager.default.temporaryDirectory.appendingPathComponent("Benchmark-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		Self.keeper.orderFront(nil)
	}

	override func tearDown() async throws {
		if let folder { try? FileManager.default.removeItem(at: folder) }
	}

	/// A PHP class of about `methods` × 8 lines.
	private func phpSource(methods: Int) -> String {
		let body = (0..<methods).map { i in
			"""
				/** Returns the label of an item. */
				public function label\(i)(Item $item, int $count = \(i)): string
				{
					$name = $item->getName() ?? 'unknown';
					return sprintf("%s (%d) {$item->id}", $name, $count + \(i)); // formatted
				}


			"""
		}.joined()
		return "<?php\n\ndeclare(strict_types=1);\n\nnamespace App\\Model;\n\nfinal class Labels\n{\n\(body)}\n"
	}

	private func report(_ name: String, _ samples: [Double], percentile: Double, budget: Double,
	                    file: StaticString = #filePath, line: UInt = #line) {
		let sorted = samples.sorted()
		guard !sorted.isEmpty else { return XCTFail("\(name): nothing measured", file: file, line: line) }
		let value = sorted[min(sorted.count - 1, Int(Double(sorted.count) * percentile))] * 1000
		let median = sorted[sorted.count / 2] * 1000
		print(String(format: "BENCHMARK %@: median %.3f ms, p%.0f %.3f ms, budget %.0f ms (%d samples)",
		             name, median, percentile * 100, value, budget, sorted.count))
		XCTAssertLessThan(value, budget, name, file: file, line: line)
	}

	private func seconds(_ body: () throws -> Void) rethrows -> Double {
		let start = ContinuousClock.now
		try body()
		let d = (ContinuousClock.now - start).components
		return Double(d.seconds) + Double(d.attoseconds) * 1e-18
	}

	private func window(with editor: EditorView) -> NSWindow {
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
		window.isReleasedWhenClosed = false
		let scroll = NSScrollView(frame: window.contentView!.bounds)
		scroll.documentView = editor
		window.contentView = scroll
		GutterView.install(for: editor)
		editor.updateSize()
		window.makeKeyAndOrderFront(nil)
		window.makeFirstResponder(editor)
		window.displayIfNeeded()
		CATransaction.flush()
		return window
	}

	func testKeyPressToCommit() throws {
		let url = folder.appendingPathComponent("Labels.php")
		try phpSource(methods: 600).write(to: url, atomically: true, encoding: .utf8)
		let document = try FileDocument.load(url)
		let editor = EditorView(document: document.text)
		let window = window(with: editor)
		defer { window.close() }
		editor.moveCaret(to: editor.rope.offset(ofLine: 12))
		let monitor = LatencyMonitor(view: editor)
		editor.latencyMonitor = monitor
		for _ in 0..<500 {
			let key = try XCTUnwrap(NSEvent.keyEvent(
				with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
				windowNumber: window.windowNumber, context: nil, characters: "x", charactersIgnoringModifiers: "x",
				isARepeat: false, keyCode: 7))
			editor.keyDown(with: key)
			RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
		}
		XCTAssertEqual(monitor.commits.count, 500)
		report("key press to commit", monitor.commits, percentile: 0.99, budget: 8)
	}

	func testRelexOfALine() throws {
		var rope = Rope(phpSource(methods: 2000))
		let highlighter = SyntaxHighlighter(lexer: SyntaxLanguage.php.lexer, lineCount: rope.lineCount)
		let line = rope.lineCount / 2
		_ = highlighter.tokens(line: line, in: rope)
		var samples: [Double] = []
		for _ in 0..<500 {
			let offset = rope.offset(ofLine: line)
			rope.replace(offset..<offset, with: " ")
			samples.append(seconds {
				highlighter.edit(firstLine: line, oldLastLine: line, newLastLine: line, in: rope)
				_ = highlighter.tokens(line: line, in: rope)
			})
		}
		report("relex of a line", samples, percentile: 0.99, budget: 1)
	}

	func testOpeningATenMegabyteFile() throws {
		let source = phpSource(methods: 100)
		let data = Data(String(repeating: source, count: 10_000_000 / source.utf8.count + 1).utf8.prefix(10_000_000))
		let samples = try (0..<10).map { i in
			let url = folder.appendingPathComponent("large\(i).php") // a new document each time
			try data.write(to: url)
			var opened: NSWindow?
			let time = try seconds {
				let document = try FileDocument.load(url)
				opened = window(with: EditorView(document: document.text))
			}
			opened?.close()
			return time
		}
		report("open a 10 MB file", samples, percentile: 0.9, budget: 300)
	}

	func testParsingACommonPHPFile() {
		let bytes = Array(phpSource(methods: 50).utf8) // about 400 lines
		var nodes = 0
		let samples = (0..<200).map { _ in seconds { nodes = PHPParser.parse(bytes).nodes.count } }
		XCTAssertGreaterThan(nodes, 500)
		report("parse of a PHP file", samples, percentile: 0.99, budget: 2)
	}

	func testOpenByName() async throws {
		for i in 0..<200 {
			let directory = folder.appendingPathComponent("vendor/package\(i)/src")
			try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
			for j in 0..<100 {
				try Data().write(to: directory.appendingPathComponent("SomeClassName\(j).php"))
			}
		}
		let index = PathIndex(root: folder)
		index.build()
		await withCheckedContinuation { c in index.whenReady { c.resume() } }
		XCTAssertEqual(index.count, 20_000)
		let samples = ["s", "scn", "package12some", "classname99", "nothingmatches"].flatMap { query in
			(0..<20).map { _ in seconds { _ = index.search(query) } }
		}
		report("open by name", samples, percentile: 0.99, budget: 50)
	}

	/// A project with one PHP file restored from the last session, left alone for a while.
	///
	/// A launch ends in one of two states about 10 MB apart with the same live heap: freed pages
	/// stay counted after some one-off work, at random. The budget is for the lowest of five
	/// launches, the highest one is bounded so that the other state cannot grow unnoticed.
	func testIdleMemory() async throws {
		var samples: [Double] = []
		for launch in 0..<5 {
			samples.append(try await idleMegabytes(in: folder.appendingPathComponent("launch\(launch)")))
		}
		let lowest = try XCTUnwrap(samples.min()), highest = try XCTUnwrap(samples.max())
		print(String(format: "BENCHMARK idle memory: lowest %.1f MB (budget 50), highest %.1f MB (limit 65), launches %@",
		             lowest, highest, samples.map { String(format: "%.1f", $0) }.joined(separator: " ")))
		XCTAssertLessThan(lowest, 50, "idle memory")
		XCTAssertLessThan(highest, 65, "idle memory after one-off work")
	}

	/// The footprint of one launch with a home folder and a project of its own in `folder`.
	private func idleMegabytes(in folder: URL) async throws -> Double {
		let home = folder.appendingPathComponent("home")
		let project = folder.appendingPathComponent("project")
		try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
		let file = project.appendingPathComponent("Labels.php")
		try phpSource(methods: 50).write(to: file, atomically: true, encoding: .utf8)
		let session = home.appendingPathComponent("Library/Application Support/MinorIDE/session.json")
		try Session(windows: [.init(project: project.path, file: file.path)], front: file.path, restore: true).save(to: session)

		let app = Process()
		app.executableURL = try XCTUnwrap(Bundle.main.executableURL)
		// CFFIXED_USER_HOME keeps the user's session, backups and settings out of reach.
		// A direct launch skips LSEnvironment, which Finder applies.
		let launchServices = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "LSEnvironment") as? [String: String])
		app.environment = launchServices.merging(["PATH": "/usr/bin:/bin", "HOME": home.path, "CFFIXED_USER_HOME": home.path,
		                                          "TMPDIR": NSTemporaryDirectory()]) { $1 }
		try app.run()
		defer {
			kill(app.processIdentifier, SIGKILL)
			app.waitUntilExit()
		}
		try await Task.sleep(for: .seconds(15))
		XCTAssertTrue(app.isRunning)
		XCTAssertFalse(FileManager.default.fileExists(atPath: session.path), "the session was not restored")
		let windows = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []
		XCTAssertTrue(windows.contains { $0[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier }, "no window")

		var usage = rusage_info_v4()
		let status = withUnsafeMutablePointer(to: &usage) {
			$0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
				proc_pid_rusage(app.processIdentifier, RUSAGE_INFO_V4, $0)
			}
		}
		XCTAssertEqual(status, 0)
		let megabytes = Double(usage.ri_phys_footprint) / 1_048_576 // as Activity Monitor counts it
		XCTAssertGreaterThan(megabytes, 0)
		return megabytes
	}
}
