import Foundation
import XCTest
@testable import MinorIDE

@MainActor
final class DatabaseSelectionTests: XCTestCase {
	func testRemembersTheConnectionOfAProject() throws {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("selection-" + UUID().uuidString)
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		let suite = "selection-" + UUID().uuidString
		let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
		defer {
			defaults.removePersistentDomain(forName: suite)
			try? FileManager.default.removeItem(at: dir)
		}
		let trust = ProjectTrust(storeURL: dir.appendingPathComponent("trust.json"))
		try trust.setTrusted(true, dir)
		let connection = DatabaseConnection(name: "b", kind: .sqlite, file: "/tmp/b.sqlite")
		try ConnectionStore(project: dir).save(connection)
		let project = Project(root: dir, trust: trust)
		defer { project.close() }

		let first = DatabaseWorkspace(project: project, defaults: defaults)
		XCTAssertNil(first.remembered)
		first.remembered = try XCTUnwrap(first.targets.first { $0.id == connection.id })
		// Another workspace, as after a restart.
		let second = DatabaseWorkspace(project: project, defaults: defaults)
		XCTAssertEqual(second.remembered?.connection, connection)

		try ConnectionStore(project: dir).remove(id: connection.id)
		XCTAssertNil(second.remembered)
	}
}
