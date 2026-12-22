import AppKit
import MinorUI

/// The bookmarks of a project (files by path, 0-based lines), kept in the app's preferences
/// like breakpoints: nothing is written into the project.
@MainActor
struct BookmarkStore {
	private static let key = "Bookmarks"
	private let project: String
	private let defaults: UserDefaults

	init(project: URL, defaults: UserDefaults = .standard) {
		self.project = project.standardizedFileURL.path
		self.defaults = defaults
	}

	var all: [String: [Int]] { (defaults.dictionary(forKey: Self.key)?[project] as? [String: [Int]]) ?? [:] }

	func lines(of file: URL) -> [Int] { all[file.standardizedFileURL.path] ?? [] }

	func set(_ lines: [Int], of file: URL) {
		var files = all
		files[file.standardizedFileURL.path] = lines.isEmpty ? nil : lines
		var projects = defaults.dictionary(forKey: Self.key) ?? [:]
		projects[project] = files.isEmpty ? nil : files
		defaults.set(projects, forKey: Self.key)
	}
}

/// A place with a bookmark. Sorted by path, then line.
struct BookmarkStop: Equatable {
	let url: URL
	let line: Int

	/// The stop after (or before) a place, wrapping around. nil without stops.
	static func next(in stops: [BookmarkStop], from place: (path: String, line: Int), forward: Bool) -> BookmarkStop? {
		let key = { (s: BookmarkStop) in (s.url.path, s.line) }
		func before(_ a: (String, Int), _ b: (String, Int)) -> Bool { a.0 != b.0 ? a.0 < b.0 : a.1 < b.1 }
		if forward { return stops.first { before(place, key($0)) } ?? stops.first }
		return stops.last { before(key($0), place) } ?? stops.last
	}
}

/// Bookmarks: lines marked in the files of the project, shown in a section of the bottom
/// panel. Selecting a row shows the line, Return or a double click also moves the focus
/// there, Delete removes the bookmark.
@MainActor
final class Bookmarks: ResultsPanel {
	private unowned let project: Project
	private let store: BookmarkStore
	private var observer: (any NSObjectProtocol)?

	private final class Entry: ResultRow {
		let stop: BookmarkStop
		let title: String
		init(_ stop: BookmarkStop, title: String) { self.stop = stop; self.title = title }
	}

	private var entries: [Entry] = []

	init(project: Project) {
		self.project = project
		store = BookmarkStore(project: project.url)
		super.init(label: Strings.panel.bookmarks)
		outline.onDelete = { [weak self] in self?.removeSelected() }
		reload()
		observer = NotificationCenter.default.addObserver(forName: FileDocument.didSave, object: nil, queue: .main) { [weak self] note in
			guard let document = note.object as? FileDocument else { return }
			MainActor.assumeIsolated {
				// Edits move bookmarks. The saved file is what they now belong to.
				guard let self, document.text.onBookmarkChange != nil, let url = document.url, self.project.contains(url) else { return }
				self.store.set(document.text.bookmarkLines, of: url)
				self.reload()
			}
		}
	}

	/// Shows the stored bookmarks in an opened file of the project and takes new ones.
	func attach(_ document: FileDocument) {
		guard document.text.onBookmarkChange == nil, let url = document.url, project.contains(url) else { return }
		document.text.setBookmarks(lines: store.lines(of: url))
		document.text.onBookmarkChange = { [weak self, weak document] in
			guard let self, let document, let url = document.url else { return }
			store.set(document.text.bookmarkLines, of: url)
			reload()
		}
	}

	// MARK: Stops

	/// Every bookmark of the project. Open files count with the lines the bookmarks moved to.
	private func stops() -> [BookmarkStop] {
		var result: [BookmarkStop] = []
		for (path, stored) in store.all {
			let url = URL(fileURLWithPath: path)
			guard FileManager.default.fileExists(atPath: path) else { continue }
			let open = FileDocument.document(for: url)?.text
			let lines = open?.onBookmarkChange != nil ? open?.bookmarkLines ?? [] : stored
			result += lines.map { BookmarkStop(url: url, line: $0) }
		}
		return result.sorted { $0.url.path != $1.url.path ? $0.url.path < $1.url.path : $0.line < $1.line }
	}

	/// The bookmark after (or before) the caret of `pane`, wrapping around into other files.
	func stop(from pane: EditorPane, forward: Bool) -> BookmarkStop? {
		let place = (pane.document.url?.standardizedFileURL.path ?? "", pane.editor.rope.line(containing: pane.editor.caret))
		return BookmarkStop.next(in: stops(), from: place, forward: forward)
	}

	func go(to stop: BookmarkStop) {
		guard let app = NSApp.delegate as? AppDelegate else { return }
		app.open(stop.url, line: stop.line, from: project)
	}

	private func reload() {
		let root = project.url.standardizedFileURL.path + "/"
		entries = stops().map { stop in
			let path = stop.url.path
			let name = path.hasPrefix(root) ? String(path.dropFirst(root.count)) : stop.url.lastPathComponent
			return Entry(stop, title: "\(name):\(stop.line + 1)   \(Self.text(of: stop))")
		}
		outline.reloadData()
		status.stringValue = entries.isEmpty ? Strings.panel.bookmarksEmpty : ""
	}

	/// The trimmed text of the line, from the open file or the disk.
	private static func text(of stop: BookmarkStop) -> String {
		let line: String
		if let rope = FileDocument.document(for: stop.url)?.text.rope {
			line = stop.line < rope.lineCount ? rope.string(in: rope.lineRange(stop.line)) : ""
		} else if let data = BoundedRead.data(stop.url, limit: 4 << 20) {
			let lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
			line = stop.line < lines.count ? String(decoding: lines[stop.line], as: UTF8.self) : ""
		} else {
			line = ""
		}
		return String(line.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
	}

	// MARK: View

	override var followsArrows: Bool { false }

	override func openSelected(focusEditor: Bool, record: Bool) {
		guard let entry = outline.item(atRow: outline.selectedRow) as? Entry else { return }
		if record { recordJump() }
		go(to: entry.stop)
		if !focusEditor { focus() }
	}

	private func removeSelected() {
		guard let entry = outline.item(atRow: outline.selectedRow) as? Entry else { return }
		let url = entry.stop.url
		if let text = FileDocument.document(for: url)?.text, text.onBookmarkChange != nil {
			text.toggleBookmark(line: entry.stop.line)
		} else {
			store.set(store.lines(of: url).filter { $0 != entry.stop.line }, of: url)
			reload()
		}
	}

	// MARK: Outline

	override var rowCount: Int { entries.count }
	override func row(_ index: Int) -> any ResultRow { entries[index] }

	override func cell(for row: any ResultRow) -> NSView? {
		guard let entry = row as? Entry else { return nil }
		let cell = cell("BookmarkRow", icon: true)
		cell.imageView?.image = NSImage(systemSymbolName: "bookmark.fill", accessibilityDescription: nil)
		cell.imageView?.contentTintColor = .systemPurple
		cell.textField?.stringValue = entry.title
		return cell
	}
}
