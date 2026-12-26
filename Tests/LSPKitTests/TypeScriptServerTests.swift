import XCTest
@testable import MinorIDE

final class TypeScriptServerTests: XCTestCase {
	private var root = URL(fileURLWithPath: "/")

	override func setUpWithError() throws {
		root = TemporaryFiles.url()
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
	}

	override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

	@discardableResult private func write(_ path: String, _ text: String = "") throws -> URL {
		let file = root.appendingPathComponent(path)
		try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
		try Data(text.utf8).write(to: file)
		return file
	}

	func testFilesOfTheServer() throws {
		func id(_ path: String) -> String? { LanguageServerKind.typeScript.languageID(for: root.appendingPathComponent(path), in: root) }
		XCTAssertEqual(id("a.ts"), "typescript")
		XCTAssertEqual(id("web/a.tsx"), "typescriptreact")
		XCTAssertEqual(id("a.vue"), "vue")
		XCTAssertNil(id("a.go"))
		// JavaScript only where the project describes it.
		XCTAssertNil(id("web/src/a.js"))
		try write("web/tsconfig.json")
		XCTAssertEqual(id("web/src/a.js"), "javascript")
		XCTAssertNil(id("www/a.js"))
		try write("old/node_modules/vue/package.json", "{\"version\": \"2.7.0\"}")
		XCTAssertNil(id("old/a.vue"))
		XCTAssertFalse(TypeScriptServer.needsVue(for: root.appendingPathComponent("old/a.ts"), in: root))
		try write("web/node_modules/vue/package.json", "{\"version\": \"3.5.48\"}")
		XCTAssertTrue(TypeScriptServer.needsVue(for: root.appendingPathComponent("web/src/a.ts"), in: root))
		XCTAssertFalse(TypeScriptServer.needsVue(for: root.appendingPathComponent("a.ts"), in: root))
		// What is above the project does not count.
		XCTAssertNil(TypeScriptServer.languageID(for: root.appendingPathComponent("web/src/a.js"), in: root.appendingPathComponent("web/src")))
	}

	func testTakesTheTypeScriptOfTheProject() throws {
		let installed = root.appendingPathComponent("installed"), file = root.appendingPathComponent("web/src/a.ts")
		let own = installed.appendingPathComponent("node_modules/typescript/lib").path
		var found = TypeScriptServer.library(for: file, in: root, installed: installed)
		XCTAssertEqual(found.path.path, own)
		XCTAssertNil(found.skipped)
		try write("web/node_modules/typescript/package.json", "{\"version\": \"7.1.2\"}")
		found = TypeScriptServer.library(for: file, in: root, installed: installed)
		XCTAssertEqual(found.path.path, own)
		XCTAssertEqual(found.skipped, "7.1.2")
		try write("web/node_modules/typescript/lib/tsserver.js")
		found = TypeScriptServer.library(for: file, in: root, installed: installed)
		XCTAssertEqual(found.path.path, root.appendingPathComponent("web/node_modules/typescript/lib").standardizedFileURL.path)
		XCTAssertNil(found.skipped)
	}

	func testInstallation() throws {
		let folder = TypeScriptServer.folder(in: root)
		// Nothing downloaded: what is there stays.
		try write("LanguageServers/typescript-0.1/a")
		XCTAssertFalse(TypeScriptServer.finish(try TypeScriptServer.prepare(in: root), in: root))
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.deletingLastPathComponent().path), ["typescript-0.1"])
		let staging = try TypeScriptServer.prepare(in: root), name = staging.lastPathComponent
		let lock = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: staging.appendingPathComponent("package-lock.json")))
		for (name, version) in [("typescript", TypeScriptServer.typeScriptVersion), ("typescript-language-server", TypeScriptServer.version), ("@vue/language-server", TypeScriptServer.vueVersion)] {
			XCTAssertEqual(lock["packages"]?["node_modules/" + name]?["version"]?.stringValue, version)
		}
		guard case .object(let packages)? = lock["packages"] else { return XCTFail("no packages") }
		for (name, package) in packages where !name.isEmpty {
			XCTAssertTrue(package["integrity"]?.stringValue?.hasPrefix("sha512-") == true && package["resolved"]?.stringValue?.hasPrefix("https://registry.npmjs.org/") == true, name)
		}
		XCTAssertNotNil(try? JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: staging.appendingPathComponent("package.json"))))
		try write("LanguageServers/\(name)/node_modules/typescript-language-server/lib/cli.mjs")
		try write("LanguageServers/\(name)/node_modules/typescript/lib/tsserver.js")
		try write("LanguageServers/\(name)/node_modules/@vue/language-server/bin/vue-language-server.js")
		XCTAssertTrue(TypeScriptServer.finish(staging, in: root))
		XCTAssertNotNil(TypeScriptServer.program(in: folder))
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.deletingLastPathComponent().path), [folder.lastPathComponent])
	}

	func testVueFilesAreNotReported() throws {
		var report = try XCTUnwrap(PublishedDiagnostics([
			"uri": "file:///a.ts", "diagnostics": [
				["range": ["start": ["line": 0, "character": 0], "end": ["line": 0, "character": 1]], "code": 2307, "message": "Cannot find module './A.vue' or its corresponding type declarations."],
				["range": ["start": ["line": 1, "character": 0], "end": ["line": 1, "character": 1]], "code": 2307, "message": "Cannot find module './b' or its corresponding type declarations."],
			],
		]))
		report.ranges = [0..<1, 5..<6]
		let kept = report.filtered(TypeScriptServer.isReported)
		XCTAssertEqual(kept.ranges, [5..<6])
		XCTAssertEqual(kept.diagnostics.map(\.range.start.line), [1])
	}

	/// The installed server over a small project. `TEST_RUNNER_MINORIDE_TYPESCRIPT=<folder>|<path of node>`, the folder as the app installs it.
	func testRealServer() async throws {
		let given = ProcessInfo.processInfo.environment["MINORIDE_TYPESCRIPT"]?.split(separator: "|").map(String.init) ?? []
		try XCTSkipIf(given.count != 2, "no server given")
		let folder = URL(fileURLWithPath: given[0]), program = try XCTUnwrap(TypeScriptServer.program(in: folder))
		try write("tsconfig.json", "{\"compilerOptions\": {\"strict\": true}}")
		try write("b.ts", "import { add } from './a'\nadd(1, 2)\n")
		let source = Rope("export function add(a: number, b: number) { return a + b }\nadd('x', 1)\n"), file = try write("a.ts", source.string)
		let reported = expectation(description: "problem"), problems = Locked<[Diagnostic]>([])
		reported.assertForOverFulfill = false
		var handlers = LanguageServerHandlers()
		handlers.diagnostics = { report in
			guard !report.diagnostics.isEmpty else { return }
			problems.mutate { $0 = report.diagnostics }
			reported.fulfill()
		}
		let library = TypeScriptServer.library(for: file, in: root, installed: folder)
		let server = LanguageServer(command: ServerCommand(executable: URL(fileURLWithPath: given[1]), arguments: [program.path, "--stdio"], environment: ProcessInfo.processInfo.environment, directory: root),
		                            root: root, initializationOptions: TypeScriptServer.initializationOptions(library: library.path), handlers: handlers)
		let uri = file.absoluteString
		server.open(uri: uri, languageID: "typescript", version: 1, text: source)
		server.start()
		await fulfillment(of: [reported], timeout: 20)
		XCTAssertEqual(problems.value.map(\.code), ["2345"])
		let usages = try await server.locations(.references, uri: uri, offset: 17, in: source, includeDeclaration: true)
		XCTAssertEqual(Set(usages.compactMap { $0.url?.lastPathComponent }), ["a.ts", "b.ts"])
		let item = try await server.hierarchyItem(ofTypes: false, uri: uri, offset: 17, in: source)
		XCTAssertEqual(item?.name, "add")
		XCTAssertTrue(server.changesImports)
		let moved = try await server.imports(moving: file, to: root.appendingPathComponent("lib/sum.ts"))
		XCTAssertEqual(moved.files.map { [$0.url?.lastPathComponent] + $0.edits.map(\.newText) }, [["b.ts", "./lib/sum"]])
		await server.stop()
	}
}
