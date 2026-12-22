import AppKit
import MinorUI

/// Find Usages (⌥F7): a section of the bottom panel shared by the project's tabs, with the
/// usages from the language server by file. Selecting a line shows it in the editor, Return
/// or a double click also moves the focus there. Places in open files follow their edits
/// (anchors), so the list and the jumps stay right while you change the code.
@MainActor
final class UsagesPanel: ResultsPanel {
	private let project: Project

	private final class FileItem: ResultRow {
		let url: URL
		let path: String
		var lines: [LineItem] = []
		/// The open document whose anchors the lines follow.
		weak var doc: FileDocument?
		init(_ url: URL, _ path: String) { self.url = url; self.path = path }
		var childCount: Int { lines.count }
		func child(_ index: Int) -> any ResultRow { lines[index] }
	}

	private final class LineItem: ResultRow {
		unowned let file: FileItem
		let found: NavigationTarget
		var anchors: (start: AnchorID, end: AnchorID)?
		init(_ file: FileItem, _ target: NavigationTarget) { self.file = file; self.found = target }

		/// Where the usage is now: moved by the edits of the open file since the search.
		var target: NavigationTarget {
			guard let anchors, let rope = file.doc?.text.rope, let lo = file.doc?.text.anchors.offset(of: anchors.start),
			      let hi = file.doc?.text.anchors.offset(of: anchors.end), hi <= rope.byteCount else { return found }
			return NavigationTarget(url: file.url, bytes: lo..<max(lo, hi), in: rope)
		}
	}

	private var files: [FileItem] = []
	private var name = ""
	private var observer: NSObjectProtocol?
	private var refreshPending: Set<ObjectIdentifier> = []
	private var generation = 0
	private(set) var isSearching = false

	init(project: Project) {
		self.project = project
		super.init(label: Strings.panel.usages)
		status.stringValue = Strings.usages.emptyHint
		observer = NotificationCenter.default.addObserver(forName: FileDocument.textDidChange, object: nil, queue: .main) { [weak self] note in
			guard let doc = note.object as? FileDocument else { return }
			let id = ObjectIdentifier(doc)
			MainActor.assumeIsolated { self?.textChanged(id) }
		}
	}

	/// Anchors in the open file: the lines follow its edits from now on. The positions must
	/// fit its text (found in it, or the file was just loaded from disk).
	private func track(_ f: FileItem) {
		guard f.doc == nil, let doc = FileDocument.document(for: f.url) else { return }
		f.doc = doc
		for l in f.lines {
			l.anchors = (doc.text.anchors.add(at: l.found.range.lowerBound, bias: .after),
			             doc.text.anchors.add(at: l.found.range.upperBound, bias: .before))
		}
	}

	private func untrackAll() {
		for f in files {
			guard let doc = f.doc else { continue }
			for case let (start, end)? in f.lines.map(\.anchors) {
				doc.text.anchors.remove(start)
				doc.text.anchors.remove(end)
			}
		}
	}

	/// The lines of an edited file show their new numbers and text, after a short pause.
	private func textChanged(_ id: ObjectIdentifier) {
		guard let f = files.first(where: { $0.doc.map(ObjectIdentifier.init) == id }), refreshPending.insert(id).inserted else { return }
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self, weak f] in
			MainActor.assumeIsolated {
				guard let self else { return }
				self.refreshPending.remove(id)
				if let f, self.files.contains(where: { $0 === f }) { self.outline.reloadItem(f, reloadChildren: true) }
			}
		}
	}

	/// Runs `search` and lists what it finds, nil from it means the server did not answer.
	func show(_ name: String, _ search: @escaping @MainActor () async -> [NavigationTarget]?) {
		generation += 1
		let gen = generation
		isSearching = true
		untrackAll()
		files = []
		self.name = name
		outline.reloadData()
		status.stringValue = Strings.usages.findingUsages(name: name)
		Task { [weak self] in
			let found = await search()
			guard let self, gen == generation else { return }
			isSearching = false
			guard let found else {
				status.stringValue = Strings.usages.noAnswer
				return
			}
			var byURL: [URL: FileItem] = [:]
			for target in found {
				let file = byURL[target.url] ?? {
					let f = FileItem(target.url, NavigationController.path(target.url, root: project.url))
					byURL[target.url] = f
					files.append(f)
					return f
				}()
				file.lines.append(LineItem(file, target))
			}
			files.forEach(track)
			reloadRows()
			status.stringValue = found.isEmpty ? Strings.usages.noUsagesOf(name: name)
				: Strings.usages.title(name: name, summary: Strings.usages.usageCount(count: found.count) + " " + Strings.common.inFiles(count: files.count))
			NSAccessibility.post(element: status, notification: .valueChanged)
		}
	}

#if DEBUG
	// Snapshot mode.
	var rowsForSnapshot: [String] {
		(0..<outline.numberOfRows).map { row in
			switch outline.item(atRow: row) {
			case let f as FileItem: f.path
			case let l as LineItem: "    " + FindInFiles.lineText(l.target.line).string
			default: ""
			}
		}
	}
#endif

	// MARK: Opening

	override func openSelected(focusEditor: Bool, record: Bool) {
		let line: LineItem
		switch outline.item(atRow: outline.selectedRow) {
		case let l as LineItem: line = l
		case let f as FileItem:
			guard let first = f.lines.first else { return }
			line = first
		default: return
		}
		guard let (doc, editor) = open(line.file.url, from: project, record: record) else { return }
		let wasTracked = line.file.doc != nil
		track(line.file)
		var range = line.target.range
		// Opened earlier and edited before this list knew it: the nearest occurrence of the name.
		let found = line.target.line
		let marked = found.ranges.first.map { Array(Array(found.text.utf8)[$0.clamped(to: 0..<found.text.utf8.count)]) } ?? []
		if !wasTracked, !marked.isEmpty, doc.text.rope.string(in: range) != String(decoding: marked, as: UTF8.self) {
			let near = doc.text.rope.ranges(of: marked, wholeWord: true)
			if let best = near.min(by: { abs($0.lowerBound - range.lowerBound) < abs($1.lowerBound - range.lowerBound) }) { range = best }
		}
		reveal(range, in: editor, focusEditor: focusEditor)
	}

	// MARK: Outline

	override var rowCount: Int { files.count }
	override func row(_ index: Int) -> any ResultRow { files[index] }

	override func cell(for row: any ResultRow) -> NSView? {
		if let f = row as? FileItem {
			return fileCell(path: f.path, count: Strings.common.lineCount(count: f.lines.count))
		}
		guard let l = row as? LineItem else { return nil }
		let cell = cell("LineRow", icon: false)
		cell.textField?.attributedStringValue = FindInFiles.lineText(l.target.line)
		return cell
	}
}
