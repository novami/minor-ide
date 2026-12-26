import Foundation
import XCTest
@testable import MinorIDE

/// The refactorings as an editor asks for them: the project's index, texts of files that are not
/// open and the edits.
@MainActor
final class PHPRefactoringTests: XCTestCase {
	func testRenameAndUsagesReachClosedFiles() async throws {
		let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("refactor-" + UUID().uuidString)
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let source = "<?php\nclass Animal {}\n"
		try Data(source.utf8).write(to: root.appendingPathComponent("Animal.php"))
		// Windows line endings: the editor would load other positions than those on disk.
		try Data("<?php\r\n\r\n$a = new Animal;\r\n".utf8).write(to: root.appendingPathComponent("use.php"))
		let project = Project(root: root, trust: ProjectTrust(storeURL: root.appendingPathComponent("trust.json")))
		defer { project.close() }
		let indexer = project.startPHPIndex()
		await withCheckedContinuation { done in indexer.whenIdle { done.resume() } }
		let doc = try FileDocument.load(root.appendingPathComponent("Animal.php"))
		let offset = try XCTUnwrap(source.range(of: "Animal")).lowerBound.utf16Offset(in: source)

		let usages = try XCTUnwrap(project.phpUsages(for: doc))
		let found = await usages(offset, doc.text.rope)
		XCTAssertEqual(Set(found.map(\.url.lastPathComponent)), ["Animal.php", "use.php"])

		let rename = try await XCTUnwrap(project.phpRename(for: doc))(offset, doc.text.rope)
		XCTAssertEqual(rename.name, "Animal")
		let edit = try await rename.edit("Cat")
		let file = try XCTUnwrap(edit?.files.first { $0.uri.hasSuffix("use.php") })
		XCTAssertEqual(file.edits.map(\.newText), ["Cat"])
		XCTAssertEqual(file.edits.first?.range.start.line, 2)
		XCTAssertEqual(file.edits.first?.range.start.character, 9)

		// A refusal comes as an error that can be shown.
		do {
			_ = try await rename.edit("1x")
			XCTFail("an invalid name")
		} catch let error as RPCError {
			XCTAssertFalse(error.message.isEmpty)
		}
	}

	/// The file of a class takes the class along when it is renamed or moved in the project tree.
	func testClassFollowsItsFile() async throws {
		let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("refactor-" + UUID().uuidString)
		defer { try? FileManager.default.removeItem(at: root) }
		func write(_ path: String, _ text: String) throws {
			let url = root.appendingPathComponent(path)
			try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
			try Data(text.utf8).write(to: url)
		}
		try write("composer.json", #"{"autoload": {"psr-4": {"App\\": "app/"}}}"#)
		try write("app/Model/User.php", "<?php\r\nnamespace App\\Model;\r\n\r\nclass User { /** @return User */ function a() { return new User; } }\r\n")
		try write("app/Main.php", "<?php\r\nnamespace App;\r\n\r\nuse App\\Model\\User;\r\n\r\nrequire __DIR__ . '/Model/User.php';\r\n$a = new User;\r\n")
		try write("app/Model/Taken.php", "<?php\nnamespace App\\Model;\n\nclass Taken {}\n")
		let project = Project(root: root, trust: ProjectTrust(storeURL: root.appendingPathComponent("trust.json")))
		defer { project.close() }
		let file = root.appendingPathComponent("app/Model/User.php")
		func changes(_ url: URL, _ target: String?, _ text: String) async throws -> [String: [String]] {
			let move = try XCTUnwrap(project.pathMove(of: url, to: target))
			let edit = try await move(0, Rope(bytes: [])).edit(text)
			return try XCTUnwrap(edit).files.reduce(into: [:]) { $0[URL(string: $1.uri)?.lastPathComponent ?? ""] = $1.edits.map { "\($0.range.start.line):\($0.range.start.character) \($0.newText)" } }
		}
		// Nothing has opened a PHP file before, so the move itself waits for the index.
		let moved = try await changes(file, "app/Model/User.php", "app/Core/User.php")
		XCTAssertEqual(moved, ["User.php": ["1:10 App\\Core"], "Main.php": ["3:4 App\\Core\\User", "5:19 /Core/User.php"]])
		let renamed = try await changes(file, nil, "Person.php")
		XCTAssertEqual(renamed, ["User.php": ["3:6 Person", "3:25 Person", "3:59 Person"], "Main.php": ["3:14 Person", "5:19 /Model/Person.php", "6:9 Person"]])
		// To another folder with another name at once.
		let both = try await changes(file, "app/Model/User.php", "app/Core/Person.php")
		XCTAssertEqual(both, ["User.php": ["1:10 App\\Core", "3:6 Person", "3:25 Person", "3:59 Person"], "Main.php": ["3:4 App\\Core\\Person", "5:19 /Core/Person.php", "6:9 Person"]])
		let outside = try await changes(file, "app/Model/User.php", "bin/Person.php")
		XCTAssertEqual(outside["Main.php"], ["3:14 Person", "5:19 /../bin/Person.php", "6:9 Person"])
		// Not a name of a class, so only the file changes.
		let other = try await changes(file, nil, "User.old.php")
		XCTAssertEqual(other, ["Main.php": ["5:19 /Model/User.old.php"]])
		do {
			_ = try await changes(file, nil, "Taken.php")
			XCTFail("a taken name")
		} catch let error as RPCError {
			XCTAssertFalse(error.message.isEmpty)
		}
	}
}
