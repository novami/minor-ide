import XCTest
@testable import MinorIDE

@MainActor
final class BookmarkTests: XCTestCase {
	func testBookmarksFollowEdits() {
		let document = TextDocument(text: "a\nb\nc\n")
		let editor = EditorView(document: document)
		var changed = 0
		document.onBookmarkChange = { changed += 1 }
		document.toggleBookmark(line: 1)
		document.toggleBookmark(line: 99)
		XCTAssertEqual(document.bookmarkLines, [1])
		// A line inserted before takes the mark along, text typed at its start does not.
		document.apply(ChangeSet([(0..<0, "x\n")]), from: editor) { _ in editor.selections }
		XCTAssertEqual(document.bookmarkLines, [2])
		document.apply(ChangeSet([(4..<4, "y")]), from: editor) { _ in editor.selections }
		XCTAssertEqual(document.bookmarkLines, [2])
		document.toggleBookmark(line: 2)
		XCTAssertEqual(document.bookmarkLines, [])
		XCTAssertEqual(changed, 2)
	}

	func testStoreAndStops() throws {
		let suite = "BookmarkTests-\(UUID().uuidString)"
		let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
		defer { defaults.removePersistentDomain(forName: suite) }
		let store = BookmarkStore(project: URL(fileURLWithPath: "/p"), defaults: defaults)
		let a = URL(fileURLWithPath: "/p/a.php"), b = URL(fileURLWithPath: "/p/b.php")
		store.set([3, 9], of: a)
		store.set([1], of: b)
		XCTAssertEqual(store.lines(of: a), [3, 9])
		store.set([], of: b)
		XCTAssertEqual(store.all.keys.sorted(), ["/p/a.php"])

		let stops = [BookmarkStop(url: a, line: 3), BookmarkStop(url: a, line: 9), BookmarkStop(url: b, line: 1)]
		XCTAssertEqual(BookmarkStop.next(in: stops, from: ("/p/a.php", 3), forward: true), stops[1])
		XCTAssertEqual(BookmarkStop.next(in: stops, from: ("/p/a.php", 9), forward: true), stops[2])
		XCTAssertEqual(BookmarkStop.next(in: stops, from: ("/p/b.php", 1), forward: true), stops[0])
		XCTAssertEqual(BookmarkStop.next(in: stops, from: ("/p/a.php", 3), forward: false), stops[2])
		XCTAssertEqual(BookmarkStop.next(in: stops, from: ("/p/a.php", 5), forward: false), stops[0])
		XCTAssertNil(BookmarkStop.next(in: [], from: ("", 0), forward: true))
	}
}
