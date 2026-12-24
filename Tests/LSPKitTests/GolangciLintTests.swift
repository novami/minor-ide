import XCTest
@testable import MinorIDE

final class GolangciLintTests: XCTestCase {
	func testRunsBothVersionsAndReadsTheirReport() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("lint-" + UUID().uuidString)
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: root) }
		XCTAssertFalse(GolangciLint.isConfigured(root))
		try Data().write(to: root.appendingPathComponent(".golangci.yml"))
		XCTAssertTrue(GolangciLint.isConfigured(root))
		for (version, option) in [("1.64.8", "--out-format json"), ("2.3.0", "--output.json.path stdout")] {
			let tool = root.appendingPathComponent("lint-" + version)
			let script = """
			#!/bin/sh
			[ "$1" = --version ] && { echo "golangci-lint has version \(version) built"; exit 0; }
			case "$*" in *"\(option)"*"-- ./pkg ."*) ;; *) echo "$*" >&2; exit 3;; esac
			echo '{"Issues":[{"FromLinter":"errcheck","Text":"Error return value is not checked","Pos":{"Filename":"pkg/a.go","Line":3,"Column":2}},{"FromLinter":"staticcheck","Text":"SA1019: old","Pos":{"Filename":"b.go","Line":0}},{"FromLinter":"x","Text":"out","Pos":{"Filename":"../c.go","Line":1}}],"Report":{}}'
			exit 1
			"""
			try Data(script.utf8).write(to: tool)
			try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
			let found = try GolangciLint.analyse(["pkg", ""], binary: tool.path, root: root, environment: ["PATH": "/usr/bin:/bin"], timeout: 10).get()
			XCTAssertEqual(found.files, [
				"pkg/a.go": [.init(line: 3, message: "Error return value is not checked", identifier: "errcheck")],
				"b.go": [.init(line: 1, message: "SA1019: old", identifier: "SA1019")],
			])
		}
		XCTAssertNil(GolangciLint.report(Data("level=error msg=x".utf8), root: root))
	}

	/// Against the real tool: `TEST_RUNNER_MINORIDE_GOLANGCI` is its absolute path.
	func testRealToolWithModulesInFolders() throws {
		let environment = ProcessInfo.processInfo.environment
		guard let tool = environment["MINORIDE_GOLANGCI"] else { throw XCTSkip("no golangci-lint") }
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("lint-" + UUID().uuidString)
		defer { try? FileManager.default.removeItem(at: root) }
		func write(_ path: String, _ text: String) throws {
			let url = root.appendingPathComponent(path)
			try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
			try Data(text.utf8).write(to: url)
		}
		for module in ["api", "web"] {
			try write(module + "/go.mod", "module example.com/\(module)\n\ngo 1.22\n")
			try write(module + "/pkg/p.go", "package pkg\n\nimport \"os\"\n\nfunc F() {\n\tos.Remove(\"y\")\n}\n")
		}
		try write(".golangci.yml", "version: \"2\"\n")
		try write("web/.golangci.yml", "version: \"2\"\n")
		var variables = environment
		variables["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
		variables["GOLANGCI_LINT_CACHE"] = root.appendingPathComponent("cache").path
		for (folders, files) in [([], ["api/pkg/p.go", "web/pkg/p.go"]), (["web/pkg"], ["web/pkg/p.go"])] {
			let found = try GolangciLint.analyse(folders, binary: tool, root: root, environment: variables, timeout: 50).get()
			XCTAssertEqual(found.files.keys.sorted(), files)
			XCTAssertTrue(found.files.values.allSatisfy { $0.map(\.line) == [6] && $0.first?.identifier == "errcheck" })
			XCTAssertEqual(found.general, [])
		}
	}

	/// The first version names files from the module it runs in, later ones from the configuration.
	func testModulesInFolders() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("lint-" + UUID().uuidString)
		defer { try? FileManager.default.removeItem(at: root) }
		for path in ["api/go.mod", "web/go.mod", "web/.golangci.yml"] {
			let url = root.appendingPathComponent(path)
			try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
			try Data().write(to: url)
		}
		XCTAssertTrue(GolangciLint.isConfigured(root))
		XCTAssertEqual(GolangciLint.packages([], root: root), ["api": ["./..."], "web": ["./..."]])
		XCTAssertEqual(GolangciLint.packages(["api", "api/x/y", "web/z"], root: root), ["api": [".", "./x/y"], "web": ["./z"]])
		for (version, rootConfiguration) in [("1.64.8", false), ("2.3.0", false), ("2.3.0", true)] {
			if rootConfiguration {
				try FileManager.default.moveItem(at: root.appendingPathComponent("web/.golangci.yml"), to: root.appendingPathComponent(".golangci.yml"))
			}
			let tool = root.appendingPathComponent("lint")
			let script = """
			#!/bin/sh
			[ "$1" = --version ] && { echo "golangci-lint has version \(version) built"; exit 0; }
			echo '{"Issues":[{"FromLinter":"x","Text":"t","Pos":{"Filename":"\(rootConfiguration ? "web/" : "")a.go","Line":3}}],"Report":{}}'
			"""
			try Data(script.utf8).write(to: tool)
			try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
			let found = try GolangciLint.analyse(["web"], binary: tool.path, root: root, environment: ["PATH": "/usr/bin:/bin"], timeout: 10).get()
			XCTAssertEqual(Array(found.files.keys), ["web/a.go"], version)
		}
	}
}
