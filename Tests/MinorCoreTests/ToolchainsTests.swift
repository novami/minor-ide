import Foundation
import XCTest
@testable import MinorIDE

final class ToolchainsTests: XCTestCase {
	func testFindsSavesAndAppliesChoice() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		defer { try? FileManager.default.removeItem(at: root) }
		func install(_ path: String) throws -> String {
			let url = root.appendingPathComponent(path)
			try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
			XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o755]))
			return url.path
		}
		let brew = try install("opt/homebrew/opt/php@8.3/bin/php")
		let mise = try install("home/.local/share/mise/installs/php/8.1.2/bin/php")
		let other = try install("project/bin/php")
		let link = root.appendingPathComponent("bin")
		try FileManager.default.createDirectory(at: link, withIntermediateDirectories: true)
		try FileManager.default.createSymbolicLink(atPath: link.path + "/php", withDestinationPath: brew)

		let toolchains = Toolchains(home: root.path + "/home", system: root.path)
		XCTAssertEqual(toolchains.installations(.php, path: link.path), [brew, mise])

		let project = root.appendingPathComponent("project")
		try Toolchains.save([.php: mise], project: project)
		XCTAssertEqual(Toolchains.selection(project: project), [.php: mise])

		let login = LoginEnvironment(values: ["PATH": link.path], fromShell: true)
		XCTAssertEqual(toolchains.apply([.php: mise], to: login).which("php"), mise)
		// A program that is not an installation is ignored.
		XCTAssertEqual(toolchains.apply([.php: other], to: login), login)
	}
}
