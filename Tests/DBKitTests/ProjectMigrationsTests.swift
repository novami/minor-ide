import XCTest
@testable import MinorIDE

@MainActor
final class ProjectMigrationsTests: XCTestCase {
	private func project(_ files: [String: String]) throws -> Project {
		let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("migrations-" + UUID().uuidString)
		for (path, text) in files {
			let url = dir.appendingPathComponent(path)
			try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
			try text.write(to: url, atomically: true, encoding: .utf8)
		}
		let trust = ProjectTrust(storeURL: dir.appendingPathComponent("trust.json"))
		try trust.setTrusted(true, dir)
		let project = Project(root: dir, trust: trust)
		addTeardownBlock { @MainActor in
			project.close()
			try? FileManager.default.removeItem(at: dir)
		}
		return project
	}

	func testAnOpenConnectionComesFirst() async throws {
		let project = try project(["db/1.sql": "CREATE TABLE users (id int, name text);"])
		let connection = DatabaseConnection(name: "b", kind: .sqlite, file: project.url.appendingPathComponent("b.sqlite").path)
		XCTAssertTrue(FileManager.default.createFile(atPath: connection.file, contents: nil))
		try ConnectionStore(project: project.url).save(connection)
		// Other connections of the user must not be asked.
		let target = try XCTUnwrap(project.databases.targets.first { $0.id == connection.id })
		project.query.select(target)

		let before = await project.openSchema()
		XCTAssertEqual(before?.tables.map(\.name), ["users"])
		XCTAssertNotNil(before?.migrations)

		_ = try await project.databases.session(for: target).run("CREATE TABLE real (id INTEGER);", limit: 1)
		project.databases.schemaChanged()
		let open = await project.openSchema()
		XCTAssertEqual(open?.tables.map(\.name), ["real"])
		XCTAssertNil(open?.migrations)

		project.databases.disconnect(target)
		let after = await project.openSchema()
		XCTAssertEqual(after?.tables.map(\.name), ["users"])
	}

	func testFollowsFilesAndTheChoice() async throws {
		let project = try project(["db/1.sql": "CREATE TABLE users (id int);", "other/schema.sql": "CREATE TABLE notes (id int);"])
		let migrations = project.migrations
		var found = await migrations.read()
		XCTAssertEqual(found?.folder, "db")

		let new = project.url.appendingPathComponent("db/2.sql")
		try "ALTER TABLE users ADD mail text;".write(to: new, atomically: true, encoding: .utf8)
		migrations.filesChanged([new.path])
		found = await migrations.read()
		XCTAssertEqual(found?.structures.first?.columns.map(\.name), ["id", "mail"])

		try migrations.choose(.folder("other"))
		found = await migrations.read()
		XCTAssertEqual(found?.tables.map(\.name), ["notes"])
		try migrations.choose(.off)
		found = await migrations.read()
		XCTAssertNil(found)
		XCTAssertFalse(migrations.mayExist)
		try migrations.choose(.automatic)
		XCTAssertEqual(migrations.choice, .automatic)
	}
}
