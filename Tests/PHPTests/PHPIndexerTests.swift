import Foundation
import XCTest
@testable import MinorIDE

final class PHPIndexerTests: XCTestCase {
	private var root = FileManager.default.temporaryDirectory

	override func setUpWithError() throws {
		root = FileManager.default.temporaryDirectory.appendingPathComponent("PHPIndexerTests-\(UUID().uuidString)").resolvingSymlinksInPath()
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
	}

	override func tearDownWithError() throws {
		try FileManager.default.removeItem(at: root)
	}

	private func write(_ path: String, _ text: String) throws {
		let url = root.appendingPathComponent(path)
		try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
		try Data(text.utf8).write(to: url)
	}

	func testAutoloadStaysInsideTheProject() throws {
		try write("composer.json", #"{"config": {"vendor-dir": "libs"}, "autoload": {"psr-4": {"A\\": ["src/", "../out", "/etc", ""]}}}"#)
		try write("libs/composer/installed.json", """
		[{"name": "a/b", "autoload": {"classmap": ["lib/", "one.inc"], "files": ["boot.php"]}},
		 {"name": "c/d", "install-path": "../../../escape", "autoload": {"files": ["x.php"]}}]
		""")
		let autoload = PHPAutoload(root: root)
		XCTAssertEqual(autoload.folders, ["src", "libs/a/b/lib"])
		XCTAssertEqual(autoload.files, ["libs/a/b/one.inc", "libs/a/b/boot.php"])
		XCTAssertTrue(autoload.covers("libs/a/b/lib/deep/C.PHP"))
		XCTAssertFalse(autoload.covers("libs/a/b/tests/T.php"))
		XCTAssertNil(PHPAutoload.join("", "..\0"))
	}

	func testExcludedFolderIsReadOnlyWhenAutoloaded() async throws {
		try write("composer.json", #"{"autoload": {"psr-4": {"App\\": "app/"}}}"#)
		try write("app/User.php", "<?php class User {}")
		try write("old/Legacy.php", "<?php class Legacy {}")
		try write("stubs.php", "<?php class Stub {}")
		let paths = PathIndex(root: root, folders: SearchFolders(excluded: ["app"]))
		paths.build()
		let indexer = PHPIndexer(paths: paths)
		indexer.start()
		indexer.addStubs(root.appendingPathComponent("stubs.php"))
		await idle(indexer)
		XCTAssertEqual(found(indexer, ["User", "Legacy"]), ["User", "Legacy"])
		XCTAssertTrue(indexer.knowsAllNames)

		paths.choose(SearchFolders(excluded: ["app", "old"]))
		indexer.start()
		await idle(indexer)
		XCTAssertEqual(found(indexer, ["User", "Legacy"]), ["User"])
		XCTAssertFalse(indexer.knowsAllNames)
	}

	func testIndexesProjectAndAutoloadedPackagesAndFollowsChanges() async throws {
		try write(".gitignore", "/vendor/\n/temp/\n")
		try write("composer.json", "{}")
		try write("vendor/composer/installed.json", """
		{"packages": [{"name": "a/b", "install-path": "../a/b", "autoload": {"psr-4": {"B\\\\": "src"}}}]}
		""")
		try write("app/User.php", "<?php class User {}")
		try write("temp/Cache.php", "<?php class Cache {}")
		try write("vendor/a/b/src/Lib.php", "<?php class Lib {}")
		try write("vendor/a/b/tests/LibTest.php", "<?php class LibTest {}")
		let paths = PathIndex(root: root)
		paths.build()
		let indexer = PHPIndexer(paths: paths)
		indexer.start()
		await idle(indexer)
		XCTAssertEqual(found(indexer, ["User", "Cache", "Lib", "LibTest"]), ["User", "Lib"])

		try write("app/User.php", "<?php class Account {}")
		try write("app/new/Order.php", "<?php class Order {}")
		try write("temp/Other.php", "<?php class Other {}")
		try FileManager.default.removeItem(at: root.appendingPathComponent("vendor/a"))
		let changes = ["app/User.php", "app/new", "temp/Other.php", "vendor/a"].map { root.path + "/" + $0 }
		paths.update(changed: changes)
		indexer.changed(changes)
		await idle(indexer)
		await idle(indexer)
		XCTAssertEqual(found(indexer, ["User", "Account", "Order", "Other", "Lib"]), ["Account", "Order"])
	}

	private func idle(_ indexer: PHPIndexer) async {
		await withCheckedContinuation { c in indexer.whenIdle { c.resume() } }
	}

	private func found(_ indexer: PHPIndexer, _ names: [String]) -> [String] {
		names.filter { !indexer.index.declarations(of: $0, in: .type).isEmpty }
	}
}
