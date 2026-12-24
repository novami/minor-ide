import Foundation
import XCTest
@testable import MinorIDE

final class PathIndexTests: XCTestCase {
	private func rank(_ query: String, _ paths: [String]) -> [String] {
		let q = FuzzyQuery(query)
		var found: [(path: String, score: Int)] = []
		for path in paths {
			if let score = q.score(FuzzyPath(path)) { found.append((path, score)) }
		}
		found.sort { a, b in a.score == b.score ? a.path.count < b.path.count : a.score > b.score }
		return found.map(\.path)
	}

	func testRanksWordStartsCamelCaseAndFileNames() {
		let paths = ["app/UI/Home/HomePresenter.php", "app/Model/UserRepository.php", "vendor/nette/http/src/Http/Request.php",
		             "src/prettyHelper.php", "app/UI/Home/default.latte"]
		XCTAssertEqual(rank("hp", paths).first, "app/UI/Home/HomePresenter.php")
		XCTAssertEqual(rank("userrepo", paths), ["app/Model/UserRepository.php"])
		XCTAssertEqual(rank("ur", paths).first, "app/Model/UserRepository.php")
		XCTAssertEqual(rank("home def", paths), ["app/UI/Home/default.latte"])
		XCTAssertTrue(rank("xyz", paths).isEmpty)
		XCTAssertEqual(PathIndex.positions(of: "hp", in: "app/UI/Home/HomePresenter.php"), [12, 16])
	}

	/// The system reports the project folder alone when it lost count of the changes.
	func testChangeOfTheRootReadsEverything() async throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("PathIndexTests-\(UUID().uuidString)")
		defer { try? FileManager.default.removeItem(at: root) }
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		let index = PathIndex(root: root), php = PHPIndexer(paths: index)
		index.build()
		php.start()
		await withCheckedContinuation { done in php.whenIdle { done.resume() } }
		try Data("<?php class Lost {}".utf8).write(to: root.appendingPathComponent("Lost.php"))
		index.update(changed: [index.root.path])
		php.changed([index.root.path])
		for _ in 0..<2 { await withCheckedContinuation { done in php.whenIdle { done.resume() } } }
		XCTAssertEqual(index.trackedFiles(), ["Lost.php"])
		XCTAssertEqual(php.index.declarations(of: "Lost", in: .type).count, 1)
	}

	func testBuildsUpdatesAndPrefersRecentFiles() async throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("PathIndexTests-\(UUID().uuidString)")
		defer { try? FileManager.default.removeItem(at: root) }
		let fm = FileManager.default
		try fm.createDirectory(at: root.appendingPathComponent("a/.git"), withIntermediateDirectories: true)
		try fm.createDirectory(at: root.appendingPathComponent("b"), withIntermediateDirectories: true)
		for f in ["a/main.go", "b/main.go", "a/.git/config"] { fm.createFile(atPath: root.appendingPathComponent(f).path, contents: Data()) }
		let index = PathIndex(root: root)
		index.build()
		await withCheckedContinuation { c in index.whenReady { c.resume() } }
		XCTAssertEqual(index.count, 2)
		XCTAssertEqual(index.search("main", recent: ["b/main.go"]).map(\.path), ["b/main.go", "a/main.go"])
		XCTAssertEqual(index.search("", recent: ["b/main.go", "gone.go"]).map(\.path), ["b/main.go"])

		try fm.removeItem(at: root.appendingPathComponent("a"))
		try fm.createDirectory(at: root.appendingPathComponent("c/d"), withIntermediateDirectories: true)
		fm.createFile(atPath: root.appendingPathComponent("c/d/x.php").path, contents: Data())
		index.update(changed: [root.appendingPathComponent("a").path, root.appendingPathComponent("c").path])
		await withCheckedContinuation { c in index.whenReady { c.resume() } }
		XCTAssertTrue(index.search("").isEmpty)
		XCTAssertEqual(index.search("m").map(\.path), ["b/main.go"])
		XCTAssertEqual(index.search("x").map(\.path), ["c/d/x.php"])

		// Files and a folder in one batch, a new name next to a removed one stays.
		try fm.moveItem(at: root.appendingPathComponent("c/d"), to: root.appendingPathComponent("c/dd"))
		try fm.removeItem(at: root.appendingPathComponent("b/main.go"))
		fm.createFile(atPath: root.appendingPathComponent("b/new.go").path, contents: Data())
		index.update(changed: ["c/d", "c/d/x.php", "c/dd", "b/main.go", "b/new.go"].map { root.appendingPathComponent($0).path })
		await withCheckedContinuation { c in index.whenReady { c.resume() } }
		XCTAssertEqual(Set(index.trackedFiles()), ["c/dd/x.php", "b/new.go"])
	}

	func testSearchesTwentyThousandPathsQuickly() {
		var paths: [FuzzyPath] = []
		for i in 0..<20_000 { paths.append(FuzzyPath("vendor/package\(i % 300)/src/Module\(i % 41)/SomeClassName\(i).php")) }
		let q = FuzzyQuery("modclass12")
		let start = Date()
		var hits = 0
		for p in paths where q.score(p) != nil { hits += 1 }
		XCTAssertTrue(hits > 0)
		// Debug build. The release budget (50 ms from key press) is checked in the benchmark.
		XCTAssertTrue(Date().timeIntervalSince(start) < 1)
	}

	func testGitIgnorePatterns() {
		let g = GitIgnore("""
		# build
		/build/
		*.log
		!keep.log
		docs/**/*.tmp
		a?c
		[Tt]emp
		""")
		XCTAssertEqual(g.match("build", isDirectory: true), true)
		XCTAssertEqual(g.match("src/build", isDirectory: true), nil) // anchored
		XCTAssertEqual(g.match("build", isDirectory: false), nil) // folders only
		XCTAssertEqual(g.match("x/y/error.log", isDirectory: false), true)
		XCTAssertEqual(g.match("keep.log", isDirectory: false), false)
		XCTAssertEqual(g.match("docs/a/b/c.tmp", isDirectory: false), true)
		XCTAssertEqual(g.match("docs/c.tmp", isDirectory: false), true)
		XCTAssertNil(g.match("other/c.tmp", isDirectory: false))
		XCTAssertEqual(g.match("abc", isDirectory: false), true)
		XCTAssertEqual(g.match("Temp", isDirectory: true), true)
		XCTAssertNil(g.match("tmp", isDirectory: true))
	}

	func testNewFilesAreNotCreatedThroughLinksOutOfTheProject() throws {
		let fm = FileManager.default
		let folder = fm.temporaryDirectory.appendingPathComponent("PathIndexCreate-\(UUID().uuidString)")
		defer { try? fm.removeItem(at: folder) }
		let root = folder.appendingPathComponent("project")
		try fm.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
		try fm.createSymbolicLink(atPath: root.appendingPathComponent("out").path, withDestinationPath: folder.path)
		try fm.createSymbolicLink(atPath: root.appendingPathComponent("gone").path, withDestinationPath: folder.path + "/no")
		let paths = PathIndex(root: root)
		XCTAssertTrue(paths.canCreateInside("src/A/B.php"))
		XCTAssertTrue(paths.canCreateInside("New/B.php"))
		XCTAssertFalse(paths.canCreateInside("out/A/B.php"))
		XCTAssertFalse(paths.canCreateInside("gone/B.php"))
	}

	func testIgnoredFilesRankLowerAndHiddenIgnoredFoldersAreSkipped() async throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("PathIndexIgnore-\(UUID().uuidString)")
		defer { try? FileManager.default.removeItem(at: root) }
		let fm = FileManager.default
		for d in ["vendor/lib", ".build/out", "src"] { try fm.createDirectory(at: root.appendingPathComponent(d), withIntermediateDirectories: true) }
		try "vendor/\n.build/\n".write(to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
		for f in ["vendor/lib/Router.php", ".build/out/Router.o", "src/RouterFactory.php"] { fm.createFile(atPath: root.appendingPathComponent(f).path, contents: Data()) }
		let index = PathIndex(root: root)
		index.build()
		await withCheckedContinuation { c in index.whenReady { c.resume() } }
		XCTAssertEqual(index.search("router").map(\.path), ["src/RouterFactory.php", "vendor/lib/Router.php"])
	}

	func testLibrariesRankLowerAndExcludedFoldersAreNotRead() async throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("PathIndexScope-\(UUID().uuidString)")
		defer { try? FileManager.default.removeItem(at: root) }
		func write(_ path: String) throws {
			let url = root.appendingPathComponent(path)
			try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
			try Data("{}".utf8).write(to: url)
		}
		for path in ["src/Router.php", "vendor/lib/Router.php", "node_modules/x/Router.js", "data/Router.csv"] { try write(path) }
		let index = PathIndex(root: root)
		func ready() async { await withCheckedContinuation { c in index.whenReady { c.resume() } } }
		index.build()
		await ready()
		XCTAssertEqual(Set(index.trackedFiles()), ["src/Router.php", "vendor/lib/Router.php", "data/Router.csv"])

		// Composer installed packages, so the folder is a library now.
		try write("vendor/composer/installed.json")
		index.update(changed: [root.path + "/vendor/composer/installed.json"])
		index.choose(SearchFolders(excluded: ["data"]))
		await ready()
		XCTAssertEqual(index.trackedFiles(), ["src/Router.php"])
		XCTAssertEqual(index.search("router").map(\.path), ["src/Router.php", "vendor/lib/Router.php"])

		// Changes in folders that are not read stay out.
		for path in ["data/New.csv", "node_modules/x/New.js"] { try write(path) }
		index.update(changed: ["data/New.csv", "node_modules/x/New.js", "data"].map { root.path + "/" + $0 })
		await ready()
		XCTAssertTrue(index.search("new").isEmpty)
	}
}
