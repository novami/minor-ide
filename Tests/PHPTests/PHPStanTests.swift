import XCTest
@testable import MinorIDE

final class PHPStanTests: XCTestCase {
	private var root: URL!

	override func setUpWithError() throws {
		root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
		try FileManager.default.createDirectory(at: root.appendingPathComponent("vendor/bin"), withIntermediateDirectories: true)
	}

	override func tearDownWithError() throws {
		try FileManager.default.removeItem(at: root)
	}

	func testConfigurationAndBinary() throws {
		XCTAssertFalse(PHPStan.isConfigured(root))
		try Data().write(to: root.appendingPathComponent("phpstan.neon.dist"))
		XCTAssertTrue(PHPStan.isConfigured(root))
		XCTAssertEqual(PHPStan.binary(root: root) { _ in "/usr/local/bin/phpstan" }, "/usr/local/bin/phpstan")
		let own = try script("exit 0")
		XCTAssertEqual(PHPStan.binary(root: root) { _ in "/usr/local/bin/phpstan" }, own)
	}

	func testReport() throws {
		let base = root.path
		let json = """
		{"totals":{"errors":1,"file_errors":4},"files":{
		"\(base)/src/A.php":{"errors":1,"messages":[{"message":"Wrong","line":3,"ignorable":true,"identifier":"x.y"}]},
		"\(base)/src/T.php (in context of class A)":{"errors":1,"messages":[{"message":"Trait","line":null}]},
		"\(base)/src/T.php (in context of class B)":{"errors":1,"messages":[{"message":"Trait","line":null}]},
		"/elsewhere/B.php":{"errors":1,"messages":[{"message":"Outside","line":1}]}},
		"errors":["General"]}
		"""
		let report = try XCTUnwrap(PHPStan.report(Data(json.utf8), root: root))
		XCTAssertEqual(report.files, ["src/A.php": [.init(line: 3, message: "Wrong", identifier: "x.y")],
		                              "src/T.php": [.init(line: 1, message: "Trait", identifier: nil)]])
		XCTAssertEqual(report.general, ["General"])
		let empty = #"{"totals":{"errors":0,"file_errors":0},"files":[],"errors":[]}"#
		XCTAssertEqual(PHPStan.report(Data(empty.utf8), root: root), PHPStan.Report())
		XCTAssertNil(PHPStan.report(Data("Fatal error".utf8), root: root))
	}

	func testRun() throws {
		// Reports its last argument as a problem of that file.
		let binary = try script(#"""
		for last; do :; done
		printf '{"totals":{},"files":{"%s":{"messages":[{"message":"Found","line":2}]}},"errors":[]}' "$last"
		exit 1
		"""#)
		let environment = ["PATH": "/bin:/usr/bin"]
		let found = PHPStan.analyse(["a.php"], binary: binary, root: root, environment: environment, timeout: 10)
		XCTAssertEqual(try found.get().files, ["a.php": [.init(line: 2, message: "Found", identifier: nil)]])
		let broken = try script("echo 'Invalid configuration' >&2; exit 1")
		XCTAssertEqual(PHPStan.analyse([], binary: broken, root: root, environment: environment, timeout: 10),
		               .failure(.output("Invalid configuration")))
		let excluded = try script("echo '[ERROR] No files found to analyse.' >&2; exit 1")
		XCTAssertEqual(PHPStan.analyse(["a.php"], binary: excluded, root: root, environment: environment, timeout: 10),
		               .success(PHPStan.Report()))
	}

	@MainActor func testProblemsReplaceTheBuiltInOnes() {
		let text = TextDocument(text: "<?php\n\tnew Missing();\n")
		let builtIn = EditorDiagnostic(range: 11..<18, severity: .warning, message: "Unknown", source: "PHP", code: "class.notFound")
		text.setDiagnostics([builtIn])
		let problems = [PHPStan.Problem(line: 2, message: "Not found", identifier: "class.notFound"),
		                PHPStan.Problem(line: 9, message: "Past the end", identifier: nil)]
		text.setDiagnostics(PHPStanAnalysis.diagnostics(problems, in: text.rope), from: PHPStan.source)
		XCTAssertEqual(text.diagnostics.map(\.message), ["Not found", "Past the end"])
		XCTAssertEqual(text.diagnostics.first?.range, 7..<21)
		text.setDiagnostics([], from: PHPStan.source)
		XCTAssertEqual(text.diagnostics, [])
	}

	private func script(_ body: String) throws -> String {
		let url = root.appendingPathComponent("vendor/bin/phpstan")
		try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
		try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
		return url.path
	}
}
