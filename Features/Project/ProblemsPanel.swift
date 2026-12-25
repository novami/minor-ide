import AppKit
import MinorUI

/// Problems: a section of the bottom panel with the errors, warnings and notes of
/// the language server and the PHP syntax check by file. Problems of open files follow their
/// edits. Selecting one shows it in the editor, Return or a double click also moves the focus there.
@MainActor
final class ProblemsPanel: ResultsPanel {
	private let project: Project

	private final class FileItem: ResultRow {
		let url: URL
		let path: String
		var problems: [ProblemItem] = []
		init(_ url: URL, _ path: String) { self.url = url; self.path = path }
		var childCount: Int { problems.count }
		func child(_ index: Int) -> any ResultRow { problems[index] }
	}

	private final class ProblemItem: ResultRow {
		unowned let file: FileItem
		let severity: EditorDiagnostic.Severity
		let message: String
		let source: String?
		/// 1-based, as shown.
		let line: Int, column: Int
		/// Bytes in the open document, or the server's range for a file that is not open.
		let range: Range<Int>?
		let lspRange: LSPRange?
		init(_ file: FileItem, severity: EditorDiagnostic.Severity, message: String, source: String?, line: Int, column: Int,
		     range: Range<Int>?, lspRange: LSPRange?) {
			self.file = file
			self.severity = severity
			self.message = message
			self.source = source
			self.line = line
			self.column = column
			self.range = range
			self.lspRange = lspRange
		}
	}

	private var files: [FileItem] = []
	/// Told the number of errors and warnings after every change (the status bar).
	var onCounts: [(_ errors: Int, _ warnings: Int) -> Void] = []
	private(set) var counts = (errors: 0, warnings: 0)
	private var observers: [any NSObjectProtocol] = []
	private var reloadPending = false

	init(project: Project) {
		self.project = project
		super.init(label: Strings.panel.problems)
		for services in project.languageServers.all { services.onProblems.append { [weak self] in self?.scheduleReload() } }
		for analysis in project.analyses { analysis.onChange.append { [weak self] in self?.scheduleReload() } }
		observers.append(NotificationCenter.default.addObserver(forName: FileDocument.textDidChange, object: nil, queue: .main) { [weak self] note in
			guard let doc = note.object as? FileDocument else { return }
			MainActor.assumeIsolated {
				if doc.text.hasDiagnostics { self?.scheduleReload() }
			}
		})
		observers.append(NotificationCenter.default.addObserver(forName: TextDocument.syntaxCheckDidChange, object: nil, queue: .main) { [weak self] _ in
			MainActor.assumeIsolated { self?.scheduleReload() }
		})
		reload()
	}

	/// Reloads once after the current burst (a publish per file, typing).
	private func scheduleReload() {
		guard !reloadPending else { return }
		reloadPending = true
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
			MainActor.assumeIsolated {
				self?.reloadPending = false
				self?.reload()
			}
		}
	}

	/// Files with problems by path. Hints are left out (they are only dotted in the editor).
	func reload() {
		let services = project.languageServers
		var byURL: [URL: FileItem] = [:]
		func file(_ url: URL) -> FileItem {
			if let f = byURL[url] { return f }
			let f = FileItem(url, NavigationController.path(url, root: project.url))
			byURL[url] = f
			return f
		}
		var tracked: Set<URL> = []
		for doc in FileDocument.all where services.isTracking(doc) || isChecked(doc) {
			guard let url = doc.url?.standardizedFileURL else { continue }
			tracked.insert(url)
			let rope = doc.text.rope
			for d in doc.text.diagnostics where d.severity != .hint {
				let f = file(url), line = rope.line(containing: d.range.lowerBound)
				let column = rope.utf16Offset(ofByte: d.range.lowerBound) - rope.utf16Offset(ofByte: rope.offset(ofLine: line)) + 1
				f.problems.append(ProblemItem(f, severity: d.severity, message: d.message, source: d.source, line: line + 1, column: column,
				                              range: d.range, lspRange: nil))
			}
		}
		for (uri, report) in services.problems {
			guard let url = URL(string: uri)?.standardizedFileURL, url.isFileURL, !tracked.contains(url) else { continue }
			for d in report.diagnostics where d.severity != .hint {
				let f = file(url)
				f.problems.append(ProblemItem(f, severity: EditorDiagnostic.Severity(rawValue: d.severity.rawValue) ?? .error, message: d.message,
				                              source: d.source, line: d.range.start.line + 1, column: d.range.start.character + 1,
				                              range: nil, lspRange: d.range))
			}
		}
		for analysis in project.analyses { for (path, found) in analysis.results {
			let url = project.url.appendingPathComponent(path).standardizedFileURL
			guard !tracked.contains(url) else { continue }
			let f = file(url)
			for problem in found.problems {
				let start = Position(line: problem.line - 1, character: 0)
				f.problems.append(ProblemItem(f, severity: analysis.tool.severity(of: problem), message: problem.message, source: analysis.tool.source, line: problem.line,
				                              column: 1, range: nil, lspRange: LSPRange(start: start, end: start)))
			}
		} }
		for f in byURL.values { f.problems.sort { ($0.line, $0.column, $0.severity) < ($1.line, $1.column, $1.severity) } }
		// Keep the selected problem selected.
		let selected = (outline.item(atRow: outline.selectedRow) as? ProblemItem).map { ($0.file.url, $0.line, $0.message) }
		files = byURL.values.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
		reloadRows()
		if let selected, let item = files.first(where: { $0.url == selected.0 })?.problems.first(where: { $0.line == selected.1 && $0.message == selected.2 }) {
			outline.selectRowIndexes([outline.row(forItem: item)], byExtendingSelection: false)
		}
		updateStatus()
	}

	/// A project file shown in an editor and checked by the built-in parser.
	private func isChecked(_ doc: FileDocument) -> Bool {
		guard let url = doc.url, doc.text.checksSyntax || doc.text.checksStatements, !doc.text.views.isEmpty else { return false }
		return project.contains(url)
	}

	private static func words(_ tool: AnalysisTool) -> (running: String, notFound: String, noResult: String, failed: (String) -> String) {
		switch tool.source {
		case GolangciLint.source: (Strings.golangci.analyzing, Strings.golangci.notFound, Strings.golangci.noResult, { Strings.golangci.failed(message: $0) })
		case Oxlint.source: (Strings.oxlint.analyzing, Strings.oxlint.notFound, Strings.oxlint.noResult, { Strings.oxlint.failed(message: $0) })
		case ComposerCheck.source: (Strings.composer.checking, Strings.run.notFound(tool: "composer"), Strings.composer.noResult, { Strings.composer.failed(message: $0) })
		default: (Strings.phpstan.analyzing, Strings.phpstan.notFound, Strings.phpstan.noResult, { Strings.phpstan.failed(message: $0) })
		}
	}

	private func updateStatus() {
		let all = files.flatMap(\.problems)
		let errors = all.count { $0.severity == .error }, warnings = all.count { $0.severity == .warning }
		let notes = all.count - errors - warnings
		counts = (errors, warnings)
		for tell in onCounts { tell(errors, warnings) }
		let old = status.stringValue
		if all.isEmpty {
			if project.languageServers.isRunning || project.analyses.contains(where: \.hasReport) || FileDocument.all.contains(where: isChecked) {
				status.stringValue = Strings.problems.noProblems
			} else {
				status.stringValue = Strings.panel.problemsEmpty
			}
		} else {
			var parts: [String] = []
			if errors > 0 { parts.append(Strings.problems.errorCount(count: errors)) }
			if warnings > 0 { parts.append(Strings.problems.warningCount(count: warnings)) }
			if notes > 0 { parts.append(Strings.problems.noteCount(count: notes)) }
			status.stringValue = parts.joined(separator: ", ") + " " + Strings.common.inFiles(count: files.count)
		}
		status.toolTip = nil
		for analysis in project.analyses {
			let words = Self.words(analysis.tool)
			switch analysis.status {
			case .idle: break
			case .running: status.stringValue = words.running + " " + (all.isEmpty ? "" : status.stringValue)
			case .notFound: status.stringValue = words.notFound
			case .noResult: status.stringValue = words.noResult
			case .failed(let said):
				let message = said.split(whereSeparator: \.isNewline).joined(separator: " ")
				status.stringValue = words.failed(message)
				status.toolTip = said
			}
		}
		if status.stringValue != old { NSAccessibility.post(element: status, notification: .valueChanged) }
	}

#if DEBUG
	// Snapshot mode.
	var rowsForSnapshot: [String] {
		(0..<outline.numberOfRows).map { row in
			switch outline.item(atRow: row) {
			case let f as FileItem: f.path
			case let p as ProblemItem: "    \(p.line):\(p.column) \(p.message)"
			default: ""
			}
		}
	}
#endif

	// MARK: Opening

	override func openSelected(focusEditor: Bool, record: Bool) {
		let problem: ProblemItem
		switch outline.item(atRow: outline.selectedRow) {
		case let p as ProblemItem: problem = p
		case let f as FileItem:
			guard let first = f.problems.first else { return }
			problem = first
		default: return
		}
		guard let (doc, editor) = open(problem.file.url, from: project, record: record) else { return }
		let start: Int
		if let range = problem.range {
			start = range.lowerBound
		} else if let lsp = problem.lspRange {
			start = doc.text.rope.byteOffset(of: lsp.start, encoding: project.languageServers.encoding(ofProblemsIn: problem.file.url))
		} else {
			return
		}
		reveal(start..<start, in: editor, focusEditor: focusEditor)
	}

	// MARK: Outline

	override var rowCount: Int { files.count }
	override func row(_ index: Int) -> any ResultRow { files[index] }

	override func cell(for row: any ResultRow) -> NSView? {
		if let f = row as? FileItem {
			return fileCell(path: f.path, count: Strings.common.problemCount(count: f.problems.count))
		}
		guard let p = row as? ProblemItem else { return nil }
		let cell = cell("ProblemRow", icon: true)
		let label = Self.showIcon(of: p.severity, in: cell)
		let message = p.message.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? p.message
		let place = Strings.problems.lineColumn(line: p.line, column: p.column)
		let source = p.source.flatMap { $0.isEmpty ? nil : "  " + $0 } ?? ""
		cell.textField?.attributedStringValue = Self.text(message, detail: source + "  " + place)
		cell.toolTip = p.message
		cell.setAccessibilityLabel(label + ", " + p.message + ", " + place)
		return cell
	}
}
