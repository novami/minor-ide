import XCTest
@testable import MinorIDE

final class ComposerCheckTests: XCTestCase {
	private let json = """
	{
		"require": {
			"php": ">=8.4",
			"acme/http": "^7.0"
		},
		"require-dev": {
			"acme/old": "^1.0"
		}
	}
	"""
	private let audit = #"{"advisories":{"acme/http":[{"advisoryId":"P-1","title":"Leak","cve":"CVE-1","severity":"high"}],"acme/deep":{"1":{"advisoryId":"P-2","title":"Loop","cve":null}}},"abandoned":{"acme/old":"acme/new"}}"#
	private let outdated = #"{"locked":[{"name":"acme/http","version":"7.1.0","latest":"8.0.0","latest-status":"update-possible"},{"name":"acme/old","version":"1.0","latest":"1.0","latest-status":"up-to-date"}]}"#

	/// A stand-in for `composer` answering with the given texts.
	private func analyse(audit: String, status: Int = 0, outdated: String) throws -> Result<PHPStan.Report, PHPStan.Failure> {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("composer-" + UUID().uuidString)
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		addTeardownBlock { try? FileManager.default.removeItem(at: root) }
		XCTAssertFalse(ComposerCheck.isConfigured(root))
		for (name, text) in [("composer.json", json), ("composer.lock", "{}"), ("a", audit), ("o", outdated),
		                     ("tool", "#!/bin/sh\ncase \"$*\" in *--no-plugins*--no-scripts*) ;; *) exit 9;; esac\n[ \"$1\" = audit ] && { cat a; exit \(status); }\ncat o\n")] {
			try Data(text.utf8).write(to: root.appendingPathComponent(name))
		}
		XCTAssertTrue(ComposerCheck.isConfigured(root))
		let tool = root.appendingPathComponent("tool").path
		try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool)
		return ComposerCheck.analyse(binary: tool, root: root, environment: ["PATH": "/usr/bin:/bin"], container: nil, timeout: 20)
	}

	func testProblemsStandAtTheirPackages() throws {
		// A warning before the report and the status of a finding are no failure.
		let report = try analyse(audit: "Deprecated: x\n" + audit, status: 1, outdated: outdated).get()
		let problems = try XCTUnwrap(report.files["composer.json"])
		XCTAssertEqual(problems.map(\.line), [2, 4, 4, 7])
		XCTAssertEqual(problems.map(\.isNote), [false, false, true, true])
		XCTAssertEqual(problems.map(\.identifier), ["P-2", "CVE-1", nil, nil])
		XCTAssertEqual(problems[1].message, Strings.composer.vulnerable(package: "acme/http", title: "Leak") + " (high)")
		XCTAssertEqual(problems[2].message, Strings.composer.outdated(package: "acme/http", version: "7.1.0", latest: "8.0.0"))
		XCTAssertEqual(problems[3].message, Strings.composer.replaced(package: "acme/old", replacement: "acme/new"))
	}

	func testNothingFoundAndFailure() throws {
		XCTAssertEqual(try analyse(audit: #"{"advisories":[],"abandoned":[]}"#, outdated: #"{"locked":[]}"#).get(), PHPStan.Report())
		guard case .failure(.output(let said)) = try analyse(audit: "no network", status: 100, outdated: outdated) else { return XCTFail("no failure") }
		XCTAssertEqual(said, "no network")
	}
}
