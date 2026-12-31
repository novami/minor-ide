import XCTest
@testable import MinorIDE

final class XdebugDoctorTests: XCTestCase {
	private func levels(_ facts: XdebugDoctor.Facts, listening: Bool = true) -> [XdebugDoctor.Check.Level] {
		XdebugDoctor.checks(facts: facts, location: "x", port: 9003, listeningHere: listening).map(\.level)
	}

	func testMissingExtensionFailsAndOldVersionFails() {
		XCTAssertEqual(levels(.init(version: "8.4.1", loaded: false, xdebug: nil, mode: nil, ini: nil)), [.ok, .failure, .ok])
		XCTAssertEqual(levels(.init(version: "7.4.0", loaded: true, xdebug: "2.9.8", mode: nil, ini: nil)), [.ok, .failure, .ok])
	}

	func testMissingExtensionNamesThePHPItMayBeTooNewFor() {
		let checks = XdebugDoctor.checks(facts: .init(version: "8.6.1", loaded: false, xdebug: nil, mode: nil, ini: "/x/php.ini"), location: "x", port: 9003, listeningHere: true)
		XCTAssertTrue(checks[1].detail.contains("/x/php.ini") && checks[1].detail.contains("PHP 8.6.1"), checks[1].detail)
	}

	func testModeMustIncludeDebugButOnlyWarns() {
		XCTAssertEqual(levels(.init(version: "8.4.1", loaded: true, xdebug: "3.4.1", mode: "develop,debug", ini: nil)), [.ok, .ok, .ok, .ok])
		XCTAssertEqual(levels(.init(version: "8.4.1", loaded: true, xdebug: "3.4.1", mode: "develop", ini: nil)), [.ok, .ok, .warning, .ok])
	}

	func testSettingsNameTheHostPhpReaches() {
		XCTAssertTrue(XdebugDoctor.settings(for: nil, port: 9004).contains("xdebug.client_port=9004"))
		XCTAssertTrue(XdebugDoctor.settings(for: nil, port: 9003).contains("xdebug.client_host=127.0.0.1"))
	}

	func testBusyPortIsAWarning() async throws {
		let session = XdebugSession(port: 0, mappings: []) { _ in }
		try await session.start(breakpoints: [:])
		XCTAssertEqual(XdebugDoctor.portCheck(session.listeningPort, listeningHere: false).level, .warning)
		XCTAssertEqual(XdebugDoctor.portCheck(session.listeningPort, listeningHere: true).level, .ok)
		session.stop()
	}
}
