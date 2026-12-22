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
}
