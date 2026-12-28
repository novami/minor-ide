import XCTest
@testable import MinorIDE

final class NodeToolsTests: XCTestCase {
	private var root = URL(fileURLWithPath: "/")

	override func setUpWithError() throws {
		root = TemporaryFiles.url()
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		root = root.resolvingSymlinksInPath()
	}

	override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

	@discardableResult private func write(_ path: String, _ text: String = "") throws -> URL {
		let file = root.appendingPathComponent(path)
		try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
		try Data(text.utf8).write(to: file)
		return file
	}

	func testFindsTestsInCode() {
		let points = TestPoint.points(in: Array("""
		import { describe, it } from 'vitest'
		// it('not this', () => {})
		describe('outer (a)', () => {
			it("fails 'here'", () => { expect('it("x", ').toBe(3) })
			test.each([[1], [2]])('row %d of $name.first', (n) => {})
			describe.skip(`inner`, () => {
				it.only(
					'deep', async () => {})
			})
			it(`v ${x}`, () => {})
			object.test('no'); submit('no')
		})
		it('last\\'s', () => {})
		it(name, () => {})
		""".utf8), file: "a.test.ts")
		XCTAssertEqual(points.map { "\($0.line) \($0.name)" }, [
			"2 outer (a)", "3 fails 'here'", "4 row %d of $name.first", "5 inner", "6 deep", "9 v ${x}", "12 last's",
		])
		XCTAssertEqual(points.map(\.pattern), [
			#"^outer \(a\) "#, #"^outer \(a\) (> )?fails 'here'$"#, #"^outer \(a\) (> )?row .* of .*$"#, #"^outer \(a\) (> )?inner "#,
			#"^outer \(a\) (> )?inner (> )?deep$"#, #"^outer \(a\) (> )?.*$"#, "^last's$",
		])
		XCTAssertEqual(points.map(\.isClass), [true, false, false, true, false, false, false])
		XCTAssertTrue(TestPoint.points(in: Array("it('a', () => {".utf8), file: "a.spec.js").count == 1)
	}

	func testCounterparts() {
		let files = ["web/src/User.vue", "web/tests/User.spec.ts", "web/src/User.d.ts", "app/User.php", "web/src/Users.ts"]
		XCTAssertEqual(TestPoint.counterparts(of: "web/tests/User.spec.ts", among: files), ["web/src/User.vue"])
		XCTAssertEqual(TestPoint.counterparts(of: "web/src/User.vue", among: files), ["web/tests/User.spec.ts"])
	}

	func testVitestCommands() throws {
		let test = try write("web/src/a.test.ts")
		XCTAssertFalse(ProjectRun.canTest(root))
		XCTAssertFalse(ProjectRun.canTest(file: test, root: root))
		try write("web/node_modules/.bin/vitest")
		func command(_ request: ProjectRun.Request) throws -> ProjectRun.Command? { try ProjectRun.commands(request, root: root) { _ in nil }.get().first }
		let all = try XCTUnwrap(command(.tests))
		XCTAssertEqual([all.title, all.directory.lastPathComponent] + all.arguments, ["Vitest web", "web", "run"])
		let measuring = try XCTUnwrap(command(.coverage))
		XCTAssertTrue(measuring.measuresCoverage)
		XCTAssertEqual(measuring.measuring(to: URL(fileURLWithPath: "/r")).arguments, ["run", "--coverage.enabled", "--coverage.reportOnFailure", "--coverage.reporter=clover", "--coverage.reportsDirectory=/r"])
		XCTAssertEqual(measuring.measuring(to: URL(fileURLWithPath: "/r")).variables, [])
		XCTAssertEqual(try command(.testFile(test))?.arguments, ["run", test.path])
		let one = try XCTUnwrap(command(.test(test, name: "^a (> )?b$")))
		XCTAssertEqual(one.arguments, ["run", test.path, "--testNamePattern=^a (> )?b$"])
		XCTAssertEqual(one.reporting(to: URL(fileURLWithPath: "/r")).arguments.suffix(3), ["--reporter=default", "--reporter=junit", "--outputFile.junit=/r"])
		let failure = TestFailure(name: "a (x) > b", message: "", file: test, line: 1)
		XCTAssertEqual(all.rerunning([failure]).arguments, ["run", test.path, #"--testNamePattern=^a \(x\) (> )?b$"#])
	}

	func testScriptCommands() throws {
		let script = try write("web/tools/a.js"), typed = try write("web/tools/b.ts")
		try write("web/package.json", "{}")
		func command(_ file: URL, node: String? = "/n/node") -> [String]? {
			(try? ProjectRun.commands(.file(file), root: root, which: { $0 == "node" ? node : nil }).get().first).map { [$0.executable, $0.arguments[0], $0.directory.lastPathComponent] }
		}
		XCTAssertEqual(command(script), ["/n/node", script.path, "web"])
		XCTAssertEqual(command(typed), ["/n/node", typed.path, "web"])
		XCTAssertNil(command(script, node: nil))
		// The Node of a container is not at the place of this Mac's.
		try write("web/node_modules/@esbuild/linux-arm64/package.json")
		XCTAssertEqual(command(script), ["node", script.path, "web"])
		try write("web/node_modules/.bin/tsx")
		XCTAssertEqual(command(typed), [root.appendingPathComponent("web/node_modules/.bin/tsx").path, typed.path, "web"])
		for name in ["a.d.ts", "a.test.ts", "a.vue"] { XCTAssertFalse(ProjectRun.canRun(root.appendingPathComponent(name)), name) }
	}

	func testVitestReport() throws {
		try write("src/a.test.ts")
		let report = """
		<?xml version="1.0" encoding="UTF-8" ?><testsuites><testsuite name="src/a.test.ts">
		<testcase classname="src/a.test.ts" name="outer &gt; fails" time="0"><failure message="expected 2 to be 3" type="AssertionError">
		AssertionError: expected 2 to be 3

		- 3
		+ 2

		 ❯ helper node_modules/x/index.js:9:1
		 ❯ src/a.test.ts:4:19
		</failure></testcase><testcase classname="src/a.test.ts" name="passes" time="0"></testcase></testsuite></testsuites>
		"""
		let found = try XCTUnwrap(TestReport.vitest(Data(report.utf8), directory: root, root: root))
		XCTAssertEqual(found.map(\.name), ["outer > fails"])
		XCTAssertEqual(found.first?.message, "AssertionError: expected 2 to be 3\n\n- 3\n+ 2")
		XCTAssertEqual(found.first?.line, 4)
		XCTAssertEqual(found.first?.file?.lastPathComponent, "a.test.ts")
	}

	func testVitestCoverage() throws {
		let source = try write("web/src/a.ts"), report = root.appendingPathComponent("report")
		try write("report/clover.xml", """
		<?xml version="1.0" encoding="UTF-8"?><coverage clover="3.2.0"><project name="All files"><package name="src"><file name="a.ts" path="\(source.path)">
		<line num="1" count="3" type="stmt"/><line num="2" count="0" type="cond" truecount="0" falsecount="2"/><line num="3" count="0" type="stmt"/></file></package></project></coverage>
		""")
		let command = ProjectRun.Command(title: "", executable: "vitest", arguments: ["run"], directory: root.appendingPathComponent("web"), suite: .vitest)
		let found = try XCTUnwrap(TestCoverage.files(of: command, report: report, root: root)?.first)
		XCTAssertTrue(found.key.hasSuffix("web/src/a.ts"))
		XCTAssertEqual(found.value.lines, [1: true, 2: false, 3: false])
		XCTAssertEqual(found.value.percent, 33)
	}

	func testMissingCoveragePackage() throws {
		let package = NodePackage(folder: root.appendingPathComponent("web"))
		func missing() -> [String]? { package.missingCoverage(in: root).map { [$0.package, $0.program] + $0.arguments } }
		try write("web/node_modules/vitest/package.json", #"{"version": "5.1.2"}"#)
		XCTAssertEqual(missing(), ["@vitest/coverage-v8", "npm", "install", "--save-dev", "@vitest/coverage-v8@5.1.2"])
		try write("web/vitest.config.ts", "test: { coverage: { provider: 'istanbul' } }")
		try write("web/node_modules/vitest/package.json", #"{"version": "--evil"}"#)
		try write("pnpm-lock.yaml")
		XCTAssertEqual(missing(), ["@vitest/coverage-istanbul", "pnpm", "add", "--save-dev", "@vitest/coverage-istanbul"])
		// Packages of a workspace may lie above.
		try write("node_modules/@vitest/coverage-v8/package.json")
		XCTAssertNil(missing())
	}

	func testOxlintReport() throws {
		let text = """
		No files found.
		{ "diagnostics": [{"message": "`debugger` statement is not allowed","code": "eslint(no-debugger)","severity": "error","help": "Remove it","filename": "src/a.vue",
		"labels": [{"span": {"offset": 31,"length": 8,"line": 3,"column": 1}}]}, {"message": "m","severity": "warning","filename": "../b.ts","labels": []}, {"message": "m","severity": "warning","filename": "c.ts","labels": []}],
		"number_of_files": 2 }
		"""
		let found = try XCTUnwrap(Oxlint.report(Data(text.utf8), folder: "web"))
		XCTAssertEqual(found.keys.sorted(), ["web/c.ts", "web/src/a.vue"])
		let problem = try XCTUnwrap(found["web/src/a.vue"]?.first)
		XCTAssertTrue(problem.isError && problem.range == 31..<39 && problem.line == 3)
		XCTAssertEqual(problem.message, "`debugger` statement is not allowed\nRemove it")
		XCTAssertNil(Oxlint.report(Data("Failed".utf8), folder: ""))
	}

	func testPackages() throws {
		try write("web/package.json", #"{"scripts": {"dev": "vite", "lint": "oxlint src scripts --fix", "ci": "oxlint && vitest"}}"#)
		try write("web/node_modules/.bin/oxlint")
		let package = try XCTUnwrap(NodePackage.having("oxlint", near: root.appendingPathComponent("web/src/a.ts"), in: root))
		XCTAssertEqual(package.name(in: root), "web")
		XCTAssertEqual(NodePackage.all(with: "oxlint", in: root).map { $0.name(in: root) }, ["web"])
		XCTAssertEqual(package.arguments(ofScriptFor: "oxlint"), ["src", "scripts", "--fix"])
		XCTAssertFalse(package.isInstalledForLinux)
		try write("web/node_modules/@oxlint/binding-linux-arm64-musl/a")
		XCTAssertTrue(package.isInstalledForLinux)
		try write("web/node_modules/@oxlint/binding-darwin-arm64/a")
		XCTAssertFalse(package.isInstalledForLinux)
	}
}
