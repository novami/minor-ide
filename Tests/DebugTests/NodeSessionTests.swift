import XCTest
@testable import MinorIDE

/// With the Node of this Mac, skipped without it.
final class NodeSessionTests: XCTestCase {
	private var root = URL(fileURLWithPath: "/")
	private var node = ""

	override func setUpWithError() throws {
		guard let found = ["/opt/homebrew/bin/node", "/usr/local/bin/node"].first(where: FileManager.default.isExecutableFile) else { throw XCTSkip("no Node") }
		node = found
		// A name that an address writes otherwise.
		root = TemporaryFiles.url().appendingPathComponent("můj projekt")
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
	}

	override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }

	private func write(_ path: String, _ text: String) throws -> URL {
		let file = root.appendingPathComponent(path)
		try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
		try Data(text.utf8).write(to: file)
		return file
	}

	private func start(_ file: URL, _ breakpoints: [URL: [Breakpoint]], _ events: DebugEvents, stopsOnExceptions: Bool = false) throws -> ScriptSession {
		let command = try ProjectRun.commands(.file(file), root: root) { [node] in $0 == "node" ? node : nil }.get()[0]
		let program = try XCTUnwrap(NodeProgram(command.debugging(), node: node, environment: ["PATH": "/usr/bin:/bin"]))
		let session = ScriptSession(root: root, files: [], isNode: true, stopsOnExceptions: stopsOnExceptions) { events.add($0) }
		try session.start(program, breakpoints: breakpoints)
		return session
	}

	private func place(_ session: ScriptSession) async throws -> String {
		let frame = try await session.stack(thread: 0).first
		return "\(frame?.file?.lastPathComponent ?? "") \(frame?.line ?? 0)"
	}

	/// Modules of both kinds, one made from TypeScript, and a process of its own.
	func testDebugsAProgram() async throws {
		let main = try write("main.mjs", """
		import { add } from './__lib__/add.cjs'
		import { spawnSync } from 'node:child_process'
		const sum = add(1, 2)
		console.log('sum', sum)
		spawnSync(process.execPath, ['dist/a.js'], { stdio: 'inherit', cwd: import.meta.dirname })
		process.exit(3)
		""")
		let add = try write("__lib__/add.cjs", "exports.add = (a, b) => {\n\tconst list = [a, b]\n\treturn a + b\n}\n")
		let source = try write("src/a.ts", BrowserSessionTests.typescript)
		_ = try write("dist/a.js", BrowserSessionTests.script + "//# sourceMappingURL=a.js.map")
		_ = try write("dist/a.js.map", BrowserSessionTests.map)
		let events = DebugEvents()
		let session = try start(main, [main: [Breakpoint(line: 4)], source: [Breakpoint(line: 6)],
		                               add: [Breakpoint(line: 2, condition: "a === 1"), Breakpoint(line: 3, log: "list {list}"), Breakpoint(line: 1, condition: "oops(")]], events)
		defer { session.stop() }
		_ = await events.stop()
		let first = try await place(session)
		XCTAssertEqual(first, "add.cjs 2", events.output)
		let isHidden = try await session.stack(thread: 0).allSatisfy { !$0.function.contains("inside.cjs") }
		XCTAssertTrue(isHidden)
		let variables = try await session.variables(frame: 0)
		XCTAssertEqual(variables.first { $0.name == "b" }?.value, "2")
		try await session.setValue("40", of: XCTUnwrap(variables.first { $0.name == "b" }?.target))
		let changed = try await session.variables(frame: 0)
		XCTAssertEqual(changed.first { $0.name == "b" }?.value, "40")
		try await session.step(.resume, thread: 0)
		_ = await events.stop()
		let second = try await place(session), sum = try await session.evaluate("sum", frame: 0).value
		XCTAssertEqual([second, sum], ["main.mjs 4", "41"])
		try await session.step(.over, thread: 0)
		_ = await events.stop()
		let next = try await place(session)
		XCTAssertEqual(next, "main.mjs 5")
		try await session.step(.resume, thread: 0)
		let other = await events.stop()
		let third = try await place(session)
		XCTAssertEqual(third, "a.ts 6", events.output)
		XCTAssertEqual(other?.thread, 1)
		try await session.step(.resume, thread: 1)
		let hasEnded = await events.wait { $0 == .ended(exitCode: 3) }
		XCTAssertTrue(hasEnded, events.output)
		XCTAssertTrue(events.output.contains("list [1,40]\nsum 41\n"), events.output)
		XCTAssertTrue(events.output.contains("Hi Eva 1\n"), events.output)
		XCTAssertTrue(events.output.contains("add.cjs:1"), events.output)
		XCTAssertFalse(events.output.contains("Waiting for the debugger"), events.output)
	}

	func testStopsOnExceptions() async throws {
		_ = try write("node_modules/lib/index.js", "exports.own = () => { try { null.x } catch { return 1 } }\nexports.later = () => setTimeout(() => { try { null.x } catch {} }, 1)\nexports.fail = () => { throw new Error('from lib') }\n")
		let main = try write("main.mjs", """
		import lib from 'lib'
		lib.later()
		try { lib.fail() } catch {}
		try { throw 'text' } catch {}
		await Promise.reject(new TypeError('late')).catch(() => {})
		debugger
		try { null.x } catch {}
		console.log('done')
		""")
		let events = DebugEvents(), session = try start(main, [:], events, stopsOnExceptions: true)
		defer { session.stop() }
		var found: [String] = []
		for _ in 0..<4 {
			let stop = await events.stop(), line = try await session.stack(thread: 0).first { $0.file != nil }?.line
			found.append("\(line ?? 0) \(stop?.reason ?? "") \(stop?.message ?? "")")
			if found.count == 4 { try await session.setStopsOnExceptions(false) }
			try await session.step(.resume, thread: 0)
		}
		XCTAssertEqual(found, ["3 exception Error: from lib", "4 exception \"text\"", "5 exception TypeError: late", "6 breakpoint "])
		let hasEnded = await events.wait { $0 == .ended(exitCode: 0) }
		XCTAssertTrue(hasEnded, events.output)
	}

	/// As the TypeScript compiler makes `import { add as plus } from './lib'` and its use.
	func testImportedNames() async throws {
		let source = try write("src/b.ts", "import { add as plus } from './lib'\nimport * as lib from './lib'\n\nfunction run(n: number, lib_0: number) {\n\tconsole.log(plus(n, 1), lib.zero)\n}\nfor (let i = 0; i < 4; i++) run(i, 0)\n")
		_ = try write("dist/lib.js", "exports.add = (a, b) => a + b\nexports.zero = 0\n")
		// Line 2 of the script is line 5 of the source, `plus` is at column 13 and `lib` at 25.
		let main = try write("dist/b.js", """
		const lib_1 = require('./lib'), lib = require('./lib')
		function run(n, lib_0) {
		\tconsole.log((0, lib_1.add)(n, 1), lib_2.zero)
		}
		const lib_2 = lib
		for (let i = 0; i < 4; i++) run(i, 0)
		//# sourceMappingURL=b.js.map
		""")
		_ = try write("dist/b.js.map", #"{"version":3,"sources":["../src/b.ts"],"names":[],"mappings":";AAGA;CACC,gBAAY,UAAI,QAAQ;AACzB;;AACA"}"#)
		let map = try XCTUnwrap(SourceMap(Data(contentsOf: root.appendingPathComponent("dist/b.js.map"))))
		let names = try ImportedNames(script: String(contentsOf: main, encoding: .utf8), map: map, index: 0, source: String(contentsOf: source, encoding: .utf8))
		XCTAssertEqual(names.names, ["plus": "lib_1.add", "lib": "lib_2"])
		let plus = ImportedNames.finder("plus", "lib_1.add")
		XCTAssertEqual(names.applied(to: "plus(a.plus, 'plus', ...plus) + { plus: b ? plus : c }"), "\(plus)(a.plus, 'plus', ...\(plus)) + { plus: b ? \(plus) : c }")
		XCTAssertEqual(names.applied(to: "plus(1) + lib.a", nearer: ["x"]), "(0,lib_1.add)(1) + lib_2.a")
		for same in ["surplus + a", "((n, plus) => plus)(1, 2)"] { XCTAssertEqual(names.applied(to: same), same) }
		XCTAssertEqual(names.applied(to: "plus(1)", nearer: ["plus"]), "plus(1)")

		let events = DebugEvents(), session = try start(main, [source: [Breakpoint(line: 5, condition: "plus(n, 1) === 3")]], events)
		defer { session.stop() }
		_ = await events.stop()
		let value = try await session.evaluate("[n, plus(n, 5), lib.zero]", frame: 0).value
		XCTAssertEqual(value, "[2, 7, 0]")
		let nearer = try await session.evaluate("((plus) => plus)(9)", frame: 0)
		XCTAssertEqual(nearer.value, "9")
	}

	func testListsOwnVariablesFirst() async throws {
		let main = try write("main.cjs", "let own = 1\nconsole.log(own)\n")
		let events = DebugEvents(), session = try start(main, [main: [Breakpoint(line: 2)]], events)
		defer { session.stop() }
		_ = await events.stop()
		let found = try await session.variables(frame: 0)
		XCTAssertEqual(Set(found.suffix(5).map(\.name)), ["exports", "require", "module", "__filename", "__dirname"])
		try await session.setValue("5", of: XCTUnwrap(found.first { $0.name == "own" }?.target))
		let changed = try await session.variables(frame: 0)
		XCTAssertEqual(changed.first { $0.name == "own" }?.value, "5")
		XCTAssertEqual(changed.map(\.name), found.map(\.name))
	}

	func testEvaluatesAnywayWhenAsked() async throws {
		let main = try write("main.mjs", "let reads = 0\nconst box = { get value() {\n\treads++\n\treturn 7\n} }\nconsole.log(box)\n")
		let events = DebugEvents(), session = try start(main, [main: [Breakpoint(line: 6), Breakpoint(line: 3)]], events, stopsOnExceptions: true)
		defer { session.stop() }
		_ = await events.stop()
		do {
			_ = try await session.evaluate("box.value", frame: 0)
			XCTFail("changed the program")
		} catch { XCTAssertEqual((error as? ScriptSession.Failure)?.isRefused, true) }
		let value = try await session.evaluate("box.value", frame: 0, mayChange: true).value, reads = try await session.evaluate("reads", frame: 0).value
		XCTAssertEqual([value, reads], ["7", "1"])
		do {
			_ = try await session.evaluate("(() => { while (true); })()", frame: 0, mayChange: true)
			XCTFail("never ends")
		} catch { XCTAssertEqual(error as? ScriptSession.Failure, ScriptSession.Failure(message: Strings.debug.tooLong)) }
		let place = try await place(session), after = try await session.evaluate("reads", frame: 0).value
		XCTAssertEqual([place, after], ["main.mjs 6", "1"])
		try await session.step(.resume, thread: 0)
		let hasEnded = await events.wait { $0 == .ended(exitCode: 0) }
		XCTAssertTrue(hasEnded, events.output)
	}

	func testStopEndsAllProcesses() async throws {
		let main = try write("main.cjs", "const { spawn } = require('child_process')\nconst other = spawn('/bin/sleep', ['600'])\nconsole.log('pid ' + other.pid + ' ' + process.pid)\nwhile (true) {}\n")
		let events = DebugEvents(), session = try start(main, [:], events)
		let isRunning = await events.wait { if case .output(let text) = $0 { text.contains("pid") } else { false } }
		XCTAssertTrue(isRunning, events.output)
		try await session.pause(thread: 0)
		_ = await events.stop()
		let place = try await place(session)
		XCTAssertEqual(place, "main.cjs 4")
		session.stop()
		let hasEnded = await events.wait { if case .ended = $0 { true } else { false } }
		XCTAssertTrue(hasEnded)
		let numbers = try XCTUnwrap(events.output.firstMatch(of: #/pid (\d+) (\d+)/#))
		for number in [numbers.1, numbers.2].compactMap({ Int32($0) }) { XCTAssertEqual(kill(number, 0), -1) }
	}

	func testMissingProgramIsTold() async throws {
		let events = DebugEvents()
		let command = ProjectRun.Command(title: "", executable: "/nowhere", arguments: [], directory: root)
		let session = ScriptSession(root: root, files: [], isNode: true) { events.add($0) }
		try session.start(XCTUnwrap(NodeProgram(command, node: node, environment: [:])), breakpoints: [:])
		let hasEnded = await events.wait { $0 == .ended(exitCode: 127) }
		XCTAssertTrue(hasEnded)
		XCTAssertTrue(events.output.contains("/nowhere"), events.output)
	}
}
