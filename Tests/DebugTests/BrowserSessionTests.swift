import XCTest
@testable import MinorIDE

final class BrowserSessionTests: XCTestCase {
	private final class Events: @unchecked Sendable {
		private let lock = NSLock()
		private var list: [DebugEvent] = []
		private var stops = 0
		func add(_ event: DebugEvent) { lock.withLock { list.append(event) } }
		var output: String { lock.withLock { list }.map { if case .output(let text) = $0 { text } else { "" } }.joined() }
		/// The next stop: its thread and reason.
		func stop() async -> (thread: Int, reason: String, message: String?)? {
			for _ in 0..<1500 {
				let found: (Int, String, String?)? = lock.withLock {
					let all = list.compactMap { event -> (Int, String, String?)? in if case .stopped(let thread, let reason, let message) = event { (thread, reason, message) } else { nil } }
					guard all.count > stops else { return nil }
					stops += 1
					return all[stops - 1]
				}
				if let found { return found }
				try? await Task.sleep(for: .milliseconds(10))
			}
			return nil
		}
		func wait(_ match: @escaping (DebugEvent) -> Bool) async -> Bool {
			for _ in 0..<1500 {
				if lock.withLock({ list.contains(where: match) }) { return true }
				try? await Task.sleep(for: .milliseconds(10))
			}
			return false
		}
	}

	private var root = URL(fileURLWithPath: "/")

	override func setUpWithError() throws {
		root = TemporaryFiles.url()
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		root = root.resolvingSymlinksInPath()
	}

	override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

	private static let typescript = """
	interface User { name: string; tags: string[] }

	enum Kind { A, B }

	function greet(user: User): string {
		const text: string = 'Hi ' + user.name
		return text
	}

	console.log(greet({ name: 'Eva', tags: ['x'] }), Kind.B)
	"""
	/// As the TypeScript compiler makes it.
	private static let script = """
	"use strict";
	var Kind;
	(function (Kind) {
	    Kind[Kind["A"] = 0] = "A";
	    Kind[Kind["B"] = 1] = "B";
	})(Kind || (Kind = {}));
	function greet(user) {
	    const text = 'Hi ' + user.name;
	    return text;
	}
	console.log(greet({ name: 'Eva', tags: ['x'] }), Kind.B);

	"""
	private static let map = #"{"version":3,"file":"a.js","sourceRoot":"","sources":["../src/a.ts"],"names":[],"mappings":";AAEA,IAAK,IAAa;AAAlB,WAAK,IAAI;IAAG,yBAAC,CAAA;IAAE,yBAAC,CAAA;AAAC,CAAC,EAAb,IAAI,KAAJ,IAAI,QAAS;AAElB,SAAS,KAAK,CAAC,IAAU;IACxB,MAAM,IAAI,GAAW,KAAK,GAAG,IAAI,CAAC,IAAI,CAAA;IACtC,OAAO,IAAI,CAAA;AACZ,CAAC;AAED,OAAO,CAAC,GAAG,CAAC,KAAK,CAAC,EAAE,IAAI,EAAE,KAAK,EAAE,IAAI,EAAE,CAAC,GAAG,CAAC,EAAE,CAAC,EAAE,IAAI,CAAC,CAAC,CAAC,CAAA"}"#

	func testSourceMap() throws {
		let map = try XCTUnwrap(SourceMap(Data(Self.map.utf8)))
		XCTAssertEqual(map.sources, ["../src/a.ts"])
		// `const text` is on line 6 of the source and 8 of the script.
		XCTAssertEqual(map.original(line: 7, column: 10)?.line, 5)
		XCTAssertEqual(map.generated(source: 0, line: 5)?.line, 7)
		// The interface is gone, the next code is the enum.
		XCTAssertEqual(map.generated(source: 0, line: 0)?.line, 1)
		XCTAssertNil(map.generated(source: 0, line: 40))
		XCTAssertNil(map.original(line: 0, column: 3))
		XCTAssertEqual(SourceMap(dataURL: "data:application/json;charset=utf-8;base64," + Data(Self.map.utf8).base64EncodedString())?.segments, map.segments)
		let sections = #"{"version":3,"sections":[{"offset":{"line":10,"column":0},"map":\#(Self.map)}]}"#
		XCTAssertEqual(SourceMap(Data(sections.utf8))?.generated(source: 0, line: 5)?.line, 17)
		for broken in ["", "{}", #"{"mappings":"AAAA"}"#.replacing("AAAA", with: "%%"), #"{"sources":["a"],"mappings":"gggggggggggggggggggg"}"#] { XCTAssertNil(SourceMap(Data(broken.utf8)), broken) }
	}

	func testFilesOfAddresses() {
		let files = ["frontend/src/main.ts", "frontend/src/App.vue", "frontend/src/a/main.ts", "www/assets/js/main.js", "app.js", "frontend/node_modules/x/index.js", "index.php"]
		let web = WebSources(root: URL(fileURLWithPath: "/p"), files: files)
		func file(_ address: String) -> String? { web.file(for: address)?.path }
		XCTAssertEqual(file("http://localhost:5173/src/main.ts?t=1"), "/p/frontend/src/main.ts")
		XCTAssertEqual(file("http://localhost/assets/js/main.js?v=2#x"), "/p/www/assets/js/main.js")
		XCTAssertEqual(file("http://localhost:5173/@fs/app/src/App.vue"), "/p/frontend/src/App.vue")
		XCTAssertEqual(file("webpack://web/./src/a/main.ts"), "/p/frontend/src/a/main.ts")
		XCTAssertEqual(file("http://localhost/app.js"), "/p/app.js")
		XCTAssertEqual(file("file:///p/app.js"), "/p/app.js")
		XCTAssertEqual(file("http://localhost:5173/@fs/p/frontend/src/App.vue"), "/p/frontend/src/App.vue")
		for other in ["http://localhost/node_modules/x/index.js", "http://localhost/other/lib/main.ts", "http://localhost/x/../src/main.ts", "chrome-extension://a/app.js", "", "http://localhost/", "node:fs"] { XCTAssertNil(file(other), other) }
		XCTAssertEqual(WebSources.address(of: "../src/a.ts", in: "http://h/js/a.js?v=1"), "http://h/src/a.ts")
	}

	@MainActor
	func testPage() throws {
		XCTAssertEqual(BrowserTarget.page(" localhost:5173/a "), "http://localhost:5173/a")
		XCTAssertEqual(BrowserTarget.page("https://x.test/"), "https://x.test/")
		for text in ["", "file:///etc/passwd", "javascript://x/%0aalert(1)", "http://"] { XCTAssertNil(BrowserTarget.page(text), text) }
		let suite = "BrowserTargetTests" + UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
		defer { defaults.removePersistentDomain(forName: suite) }
		XCTAssertEqual(BrowserTarget.last(for: root, defaults: defaults).address, "http://localhost/")
		let web = root.appendingPathComponent("web")
		try FileManager.default.createDirectory(at: web.appendingPathComponent("node_modules/.bin"), withIntermediateDirectories: true)
		try Data().write(to: web.appendingPathComponent("node_modules/.bin/vite"))
		try Data("export default { server: { host: true, port: 3000 } }".utf8).write(to: web.appendingPathComponent("vite.config.ts"))
		XCTAssertEqual(BrowserTarget.last(for: root, defaults: defaults).address, "http://localhost:3000/")
		BrowserTarget(address: "http://a.test/", browser: "b").save(for: root, defaults: defaults)
		XCTAssertEqual(BrowserTarget.last(for: root, defaults: defaults), BrowserTarget(address: "http://a.test/", browser: "b"))
		BrowserTarget(address: "http://me:secret@a.test/", browser: "b").save(for: root, defaults: defaults)
		XCTAssertFalse("\(defaults.dictionaryRepresentation())".contains("secret@"))
	}

	/// Runs with a real browser: set MINORIDE_BROWSER to its program. Skipped otherwise.
	func testDebugsAPageInARealBrowser() async throws {
		guard let program = ProcessInfo.processInfo.environment["MINORIDE_BROWSER"], !program.isEmpty else { throw XCTSkip("no browser given") }
		func write(_ path: String, _ text: String) throws -> URL {
			let file = root.appendingPathComponent(path)
			try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
			try Data(text.utf8).write(to: file)
			return file
		}
		let source = try write("src/a.ts", Self.typescript), page = try write("index.html", "<script src=\"plain.js?v=1\"></script><script src=\"js/a.js\"></script><script>throw new Error('late')</script>")
		_ = try write("js/a.js", Self.script + "//# sourceMappingURL=a.js.map")
		_ = try write("js/a.js.map", Self.map)
		let plain = try write("plain.js", "function add(a, b) {\n\tconst list = [a, b]\n\tlet sum = a + b\n\treturn sum\n}\nwindow.counter = 0\nfor (let i = 0; i < 3; i++) { add(i, 1) }\nconsole.log('done')\n")
		let events = Events()
		let session = BrowserSession(root: root, files: ["src/a.ts", "js/a.js", "plain.js", "index.html"]) { events.add($0) }
		try await session.start(browser: URL(fileURLWithPath: program), profile: root.appendingPathComponent("profile"), address: page.absoluteString, breakpoints: [
			plain: [Breakpoint(line: 4, condition: "a === 2"), Breakpoint(line: 3, log: "a={a} {list}"), Breakpoint(line: 6, condition: "oops(")],
			source: [Breakpoint(line: 6)],
		], arguments: ["--headless=new", "--use-mock-keychain"])
		defer { session.terminate() }

		let first = await events.stop()
		XCTAssertEqual(first?.reason, "breakpoint")
		var frames = try await session.stack(thread: 0)
		XCTAssertEqual(frames.first?.function, "add")
		XCTAssertEqual([frames.first?.file?.path, frames.first.map { String($0.line) }], [plain.path, "4"])
		var variables = try await session.variables(frame: 0)
		XCTAssertEqual(variables.filter { ["a", "b", "list", "sum"].contains($0.name) }.sorted { $0.name < $1.name }.map { "\($0.name)=\($0.value)" }, ["a=2", "b=1", "list=[2, 1]", "sum=3"])
		let list = try XCTUnwrap(variables.first { $0.name == "list" }), inside = try await session.variables(reference: list.reference)
		XCTAssertEqual(inside.prefix(2).map(\.value), ["2", "1"])
		try await session.setValue("40 + 2", of: XCTUnwrap(variables.first { $0.name == "sum" }?.target))
		try await session.setValue("7", of: XCTUnwrap(inside.first?.target))
		let watched = try await session.evaluate("sum + list[0]", frame: 0)
		XCTAssertEqual(watched.value, "49")
		do {
			_ = try await session.evaluate("window.counter++", frame: 0)
			XCTFail("changed the page")
		} catch { XCTAssertEqual((error as? BrowserSession.Failure)?.message, Strings.debug.sideEffect) }
		XCTAssertTrue(events.output.contains("a=0 [0,1]\na=1 [1,1]\n"), events.output)
		XCTAssertTrue(events.output.contains("plain.js:6"), events.output)

		try await session.step(.resume, thread: 0)
		_ = await events.stop()
		frames = try await session.stack(thread: 0)
		XCTAssertEqual(frames.map { "\($0.function) \($0.file?.lastPathComponent ?? "") \($0.line)" }, ["greet a.ts 6", "(anonymous) a.ts 10"])
		variables = try await session.variables(frame: 0)
		XCTAssertEqual(variables.first { $0.name == "user" }?.value, #"{name: "Eva", tags: Array(1)}"#)
		try await session.step(.over, thread: 0)
		_ = await events.stop()
		let next = try await session.stack(thread: 0).first?.line
		XCTAssertEqual(next, 7)
		try await session.step(.out, thread: 0)
		_ = await events.stop()
		let caller = try await session.stack(thread: 0).first?.line
		XCTAssertEqual(caller, 10)
		_ = try await session.setBreakpoints(source, [])
		try await session.setValue("setTimeout(() => location.reload(), 1500)", of: DebugValueTarget(name: "window.later", context: 0, frame: 0, literal: ""))
		try await session.step(.resume, thread: 0)
		let isTold = await events.wait { if case .output(let text) = $0 { text.contains("Error: late") } else { false } }
		XCTAssertTrue(isTold, events.output)
		XCTAssertTrue(events.output.contains("Hi Eva 1\n"), events.output)
		// A reload asks again.
		_ = try await session.setBreakpoints(plain, [Breakpoint(line: 6)])
		_ = try await session.setBreakpoints(source, [Breakpoint(line: 7)])
		_ = await events.stop()
		let reloaded = try await session.stack(thread: 0).first?.line
		XCTAssertEqual(reloaded, 6)
		try await session.step(.resume, thread: 0)
		_ = await events.stop()
		let after = try await session.stack(thread: 0).first
		XCTAssertEqual("\(after?.file?.lastPathComponent ?? "") \(after?.line ?? 0)", "a.ts 7")
		session.stop()
		let hasEnded = await events.wait { $0 == .ended(exitCode: nil) }
		XCTAssertTrue(hasEnded)
	}
}
