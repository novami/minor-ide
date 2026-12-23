import Foundation
import XCTest
@testable import MinorIDE

final class FileSearcherTests: XCTestCase {
	func project(_ files: [String: String]) throws -> URL {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("ps-" + UUID().uuidString)
		addTeardownBlock { try? FileManager.default.removeItem(at: root) }
		for (path, text) in files {
			let url = root.appendingPathComponent(path)
			try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
			try text.write(to: url, atomically: true, encoding: .utf8)
		}
		return root
	}

	func run(_ root: URL, _ o: FileSearchOptions) async throws -> ([FileSearchResult], FileSearchSummary) {
		let box = Box()
		let s = try await FileSearcher.search(root: root, o) { box.add($0) }
		return (box.items.sorted { $0.path < $1.path }, s)
	}

	func testLiteralAndIgnore() async throws {
		let root = try project(["a.go": "x\nfoo bar foo\n", "vendor/b.go": "foo", "sub/c.txt": "Foo\r\n", ".gitignore": "vendor/\n", "bin.dat": "foo\0"])
		var o = FileSearchOptions(query: "foo", caseSensitive: true)
		var (r, s) = try await run(root, o)
		XCTAssertEqual(r.map(\.path), ["a.go"])
		XCTAssertEqual(r[0].lines, [FileSearchLine(line: 1, column: 0, text: "foo bar foo", ranges: [0..<3, 8..<11])])
		XCTAssertTrue(s.matches == 2 && s.files == 1)
		o.caseSensitive = false
		(r, _) = try await run(root, o)
		XCTAssertEqual(r.map(\.path), ["a.go", "sub/c.txt"])
		XCTAssertEqual(r[1].lines[0].text, "Foo")
	}

	func testManyMatchesAcrossLines() async throws {
		let root = try project(["a.txt": "ab ab\n\nxx\nab\r\nab ab ab"])
		let r = try await run(root, FileSearchOptions(query: "ab")).0
		XCTAssertEqual(r[0].lines.map(\.line), [0, 3, 4])
		XCTAssertEqual(r[0].lines.map(\.ranges), [[0..<2, 3..<5], [0..<2], [0..<2, 3..<5, 6..<8]])
		XCTAssertEqual(r[0].lines[1].text, "ab")
	}

	func testLibrariesAndChosenFolders() async throws {
		let root = try project([
			"composer.json": "{}", "vendor/composer/installed.json": "[]", "vendor/a/x.php": "foo", "vendor/own/y.php": "foo",
			"web/node_modules/z.js": "foo", "data/d.txt": "foo", "data/keep/k.txt": "foo", "logs/l.txt": "foo", ".gitignore": "/logs/*\n/tmp/\n",
			"tmp/t.txt": "foo", "a.php": "foo",
		])
		var o = FileSearchOptions(query: "foo")
		func found() async throws -> [String] { try await run(root, o).0.map(\.path) }
		var paths = try await found()
		XCTAssertEqual(paths, ["a.php", "data/d.txt", "data/keep/k.txt"])
		o.folders = SearchFolders(excluded: ["data"], included: ["data/keep", "vendor/own", "tmp", "web/node_modules"])
		paths = try await found()
		XCTAssertEqual(paths, ["a.php", "data/keep/k.txt", "tmp/t.txt", "vendor/own/y.php", "web/node_modules/z.js"])
		// A folder asked for by name is searched anyway.
		o.folder = "data"
		paths = try await found()
		XCTAssertEqual(paths, ["data/d.txt", "data/keep/k.txt"])
		o.folder = "vendor/a"
		paths = try await found()
		XCTAssertEqual(paths, ["vendor/a/x.php"])
	}

	func testChoiceOfAFolder() throws {
		let root = try project([".gitignore": "/tmp/\n", "tmp/a": "", "data/a": ""])
		var scope = SearchScope(root: root)
		scope.folders = scope.choosing("data", searched: false)
		XCTAssertEqual(scope.folders, SearchFolders(excluded: ["data"]))
		XCTAssertTrue(scope.isLeftOut("data/a", isDirectory: false))
		scope.folders = scope.choosing("data/in", searched: true)
		XCTAssertFalse(scope.isLeftOut("data/in/a", isDirectory: false))
		scope.folders = scope.choosing("tmp", searched: true)
		XCTAssertEqual(scope.folders, SearchFolders(excluded: ["data"], included: ["data/in", "tmp"]))
		try scope.folders.save(project: root)
		XCTAssertEqual(SearchFolders(project: root), scope.folders)
		// Back to what the rules say, so nothing is kept.
		scope.folders = scope.choosing("data", searched: true)
		scope.folders = scope.choosing("tmp", searched: false)
		XCTAssertEqual(scope.folders, SearchFolders())
	}

	func testScopes() async throws {
		let root = try project(["a.php": "foo", "src/b.php": "foo", "src/c.js": "foo", "tests/d.php": "foo"])
		var o = FileSearchOptions(query: "foo")
		o.mask = "*.php, !tests/**"
		let paths1 = try await run(root, o).0.map(\.path)
		XCTAssertEqual(paths1, ["a.php", "src/b.php"])
		o.mask = ""
		o.folder = "src"
		let paths2 = try await run(root, o).0.map(\.path)
		XCTAssertEqual(paths2, ["src/b.php", "src/c.js"])
		o.folder = ""
		o.only = ["tests/d.php", "src/c.js"]
		o.mask = "*.js"
		let paths3 = try await run(root, o).0.map(\.path)
		XCTAssertEqual(paths3, ["src/c.js"])
	}

	func testRegexWholeWordUnicode() async throws {
		let root = try project(["u.txt": "žluť cat concat\n"])
		var o = FileSearchOptions(query: "cat", wholeWord: true)
		var (r, _) = try await run(root, o)
		XCTAssertEqual(r[0].lines[0].ranges, [7..<10]) // bytes: the letters ž and ť take two
		o = FileSearchOptions(query: "c\\w+t$", regex: true)
		(r, _) = try await run(root, o)
		XCTAssertEqual(r[0].lines[0].ranges, [11..<17])
		do { _ = try await run(root, FileSearchOptions(query: "(", regex: true)); XCTFail("expected an error") } catch {}
	}

	/// A pattern that backtracks without end stops with its task, not after minutes of a busy processor.
	func testSlowPatternIsCancelled() async throws {
		let root = try project(["a.txt": String(repeating: "a", count: 200) + "b"])
		let search = Task.detached { try await FileSearcher.search(root: root, FileSearchOptions(query: "(a|aa)+$", regex: true)) { _ in } }
		try await Task.sleep(for: .milliseconds(300))
		let cancelled = Date()
		search.cancel()
		_ = try? await search.value
		XCTAssertLessThan(Date().timeIntervalSince(cancelled), 5)
	}

	/// Letters outside ASCII that are another case of ASCII ones, and files that are not text.
	func testAnyCaseOutsideASCII() async throws {
		let root = try project(["kelvin.txt": "\u{212A}ey", "plain.txt": "ž KEY key monkeys", "sharp.txt": "stra\u{DF}e", "none.txt": "x"])
		try Data([0x6B, 0x65, 0x79, 0xFF]).write(to: root.appendingPathComponent("broken.txt"))
		var (r, _) = try await run(root, FileSearchOptions(query: "key"))
		XCTAssertEqual(r.map(\.path), ["kelvin.txt", "plain.txt"])
		XCTAssertEqual(r[1].lines[0].ranges, [3..<6, 7..<10, 14..<17])
		(r, _) = try await run(root, FileSearchOptions(query: "strasse"))
		XCTAssertEqual(r.map(\.path), ["sharp.txt"])
		(r, _) = try await run(root, FileSearchOptions(query: "key", wholeWord: true))
		XCTAssertEqual(r.last?.lines[0].ranges, [3..<6, 7..<10])
	}

	/// The index of paths gives the same files as reading the folders.
	func testFilesFromTheIndex() async throws {
		let root = try project(["a.txt": "x", "sub/b.txt": "x", "log/c.txt": "x", ".gitignore": "log/"])
		let paths = PathIndex(root: root)
		paths.build()
		await withCheckedContinuation { done in paths.whenReady { done.resume() } }
		for folder in ["", "sub", "log"] {
			var options = FileSearchOptions(query: "x")
			options.folder = folder
			let box = Box()
			_ = try await FileSearcher.search(root: root, options, paths: paths) { box.add($0) }
			let walked = try await run(root, options).0
			XCTAssertEqual(box.items.sorted { $0.path < $1.path }, walked)
			XCTAssertEqual(walked.count, folder.isEmpty ? 2 : 1)
		}
	}

	func testLimitAndSkip() async throws {
		let root = try project(["a.txt": "x x x x", "b.txt": "x"])
		var o = FileSearchOptions(query: "x", caseSensitive: true)
		o.maxMatches = 2
		let (_, s) = try await run(root, o)
		XCTAssertTrue(s.truncated)
		o.maxMatches = 100
		o.skip = ["a.txt"]
		let (r, _) = try await run(root, o)
		XCTAssertEqual(r.map(\.path), ["b.txt"])
	}
}

final class Box: @unchecked Sendable {
	private let lock = NSLock()
	private var all: [FileSearchResult] = []
	func add(_ r: FileSearchResult) { lock.withLock { all.append(r) } }
	var items: [FileSearchResult] { lock.withLock { all } }
}
