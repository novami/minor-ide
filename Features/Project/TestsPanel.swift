import AppKit
import MinorUI

/// Tests: a section of the bottom panel with the failed tests of the last test run, by
/// command. Selecting one shows its line, Return or a double click also moves the focus there.
@MainActor
final class TestsPanel: ResultsPanel {
	private let project: Project

	private final class RunItem: ResultRow {
		let command: ProjectRun.Command
		/// To repeat it with.
		let environment: [String: String]
		var title: String { command.title }
		var isRunning = true
		var failures: [FailureItem] = []
		init(_ command: ProjectRun.Command, environment: [String: String]) { (self.command, self.environment) = (command, environment) }
		var childCount: Int { failures.count }
		func child(_ index: Int) -> any ResultRow { failures[index] }
	}

	private final class FailureItem: ResultRow {
		/// Nil for a run that failed without naming a test.
		let failure: TestFailure?
		init(_ failure: TestFailure?) { self.failure = failure }
	}

	/// The lines the tests ran, by file.
	private final class CoverageItem: ResultRow {
		let files: [CoverageFileItem]
		/// Of all files, nil when nothing was measured.
		let percent: Int?
		/// For a run that measured nothing: whether it was one of PHP.
		let needsExtension: Bool

		init(_ found: [String: FileCoverage], root: String, needsExtension: Bool) {
			files = found.map { CoverageFileItem(path: $0.key, root: root, coverage: $0.value) }
				.sorted { ($0.coverage.percent, $0.name) < ($1.coverage.percent, $1.name) }
			percent = found.isEmpty ? nil : FileCoverage.percent(found.values.reduce(0) { $0 + $1.covered }, of: found.values.reduce(0) { $0 + $1.total })
			self.needsExtension = needsExtension
		}
		var childCount: Int { files.count }
		func child(_ index: Int) -> any ResultRow { files[index] }
	}

	private final class CoverageFileItem: ResultRow {
		let path: String
		/// The path in the project.
		let name: String
		let coverage: FileCoverage
		init(path: String, root: String, coverage: FileCoverage) {
			(self.path, self.coverage) = (path, coverage)
			name = path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path
		}
	}

	/// Called when `passed` may have changed.
	var onOutcomeChange: [() -> Void] = []
	/// Of the last run, nil before one ends.
	var passed: Bool? {
		if runs.isEmpty || runs.contains(where: \.isRunning) { return nil }
		return runs.allSatisfy(\.failures.isEmpty)
	}

	/// The commands of the last run, in the order started.
	private var runs: [RunItem] = []
	/// Those listed: the ones with failures.
	private var rows: [any ResultRow] = []
	private var coverage: [String: FileCoverage] = [:]
	private var coverageRow: CoverageItem?
	/// A file saved later does not have the lines that were measured.
	private var coverageStart = Date.distantPast
	/// The panel opens once per run, so a later failure leaves the user where they went.
	private var hasOpened = false

	init(project: Project) {
		self.project = project
		super.init(label: Strings.panel.tests)
		reload()
	}

	/// Forgets the earlier run.
	func clear() {
		runs = []
		hasOpened = false
		hideCoverage()
	}

	var hasFailures: Bool { !runs.contains(where: \.isRunning) && runs.contains { !$0.failures.isEmpty } }

	/// Repeats the runs that failed, each with its failed tests only.
	func runFailed(in terminal: ProjectTerminal) {
		let failed = runs.filter { !$0.failures.isEmpty }
		clear()
		for item in failed {
			let failures = item.failures.compactMap(\.failure)
			// A run that failed otherwise has nothing to choose from.
			var command = failures.count == item.failures.count ? item.command.rerunning(failures) : item.command
			command.measuresCoverage = false
			run(command, in: terminal, environment: item.environment)
		}
	}

	// MARK: Coverage

	var hasCoverage: Bool { coverageRow != nil }

	func hideCoverage() {
		coverage = [:]
		coverageRow = nil
		reload()
		for document in FileDocument.all where document.url.map(project.contains) == true { document.text.coverage = [:] }
	}

	/// Marks the lines of a document just opened, or of one open when the tests ended.
	func showCoverage(in document: FileDocument) {
		guard let url = document.url, let found = coverage[url.standardizedFileURL.path], !document.isEdited, document.text.coverage.isEmpty,
		      let changed = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
		      changed <= coverageStart else { return }
		let count = document.text.rope.lineCount
		document.text.coverage = Dictionary(uniqueKeysWithValues: found.lines.compactMap { $0.key <= count ? ($0.key - 1, $0.value) : nil })
	}

	private func add(_ found: [String: FileCoverage]?, needsExtension: Bool) {
		coverage = TestCoverage.merge(coverage, found ?? [:])
		coverageRow = CoverageItem(coverage, root: project.url.standardizedFileURL.path, needsExtension: needsExtension)
		for document in FileDocument.all {
			// Marked again with what the tests of another kind added.
			if document.url.map({ found?[$0.standardizedFileURL.path] != nil }) == true { document.text.coverage = [:] }
			showCoverage(in: document)
		}
	}

	/// Starts a test command in the terminal and lists its failures when it ends.
	func run(_ command: ProjectRun.Command, in terminal: ProjectTerminal, environment: [String: String]) {
		let report = TemporaryFiles.url(), measured = TemporaryFiles.url().appendingPathExtension("xml")
		if command.measuresCoverage, coverageRow == nil { coverageStart = Date() }
		let item = RunItem(command, environment: environment)
		runs.append(item)
		reload()
		let root = project.url
		// A container writes the report into its own temporary folder. It is fetched afterwards.
		let remote = command.container.map { _ in "/tmp/" + report.lastPathComponent }
		let remoteMeasured = remote == nil || !command.measuresCoverage ? nil : "/tmp/" + measured.lastPathComponent
		var started = command, environment = environment
		if command.measuresCoverage {
			started = started.measuring(to: remoteMeasured.map { URL(fileURLWithPath: $0) } ?? measured)
			if command.needsPHP { environment[ProjectRun.Command.xdebugMode.name] = ProjectRun.Command.xdebugMode.value }
		}
		started = started.reporting(to: remote.map { URL(fileURLWithPath: $0) } ?? report).contained()
		terminal.run(started, environment: environment) { [weak self, environment] status in
			guard let status else {
				// The tab was closed or taken over: nothing to say about this run.
				for file in [report, measured] { try? FileManager.default.removeItem(at: file) }
				if let container = command.container {
					let files = [remote, remoteMeasured].compactMap { $0 }
					Task.detached { for file in files { container.remove(file, environment: environment) } }
				}
				self?.runs.removeAll { $0 === item }
				self?.reload()
				return
			}
			Task { [weak self] in
				let (failures, coverage) = await Task.detached {
					defer { for file in [report, measured] { try? FileManager.default.removeItem(at: file) } }
					if let container = command.container {
						if let remote { container.fetch(remote, to: report, environment: environment) }
						if let remoteMeasured {
							let file = URL(fileURLWithPath: command.coverageFile(in: measured.path))
							try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
							container.fetch(command.coverageFile(in: remoteMeasured), to: file, environment: environment)
							if command.suite == .vitest { container.remove(remoteMeasured, environment: environment) }
						}
					}
					return (TestReport.failures(of: command, report: report, root: root),
					        command.measuresCoverage ? TestCoverage.files(of: command, report: measured, root: root) : nil)
				}.value
				guard let self else { return }
				// Not of a run that another one replaced meanwhile.
				if command.measuresCoverage, runs.contains(where: { $0 === item }) { add(coverage, needsExtension: command.needsPHP) }
				finish(item, failures ?? [], status: status)
			}
		}
	}

	private func finish(_ item: RunItem, _ failures: [TestFailure], status: Int32) {
		item.isRunning = false
		item.failures = failures.map(FailureItem.init)
		// A run that failed without naming a test (a fatal error, no tests) must not look passed.
		if failures.isEmpty, status != 0 { item.failures = [FailureItem(nil)] }
		reload()
		guard !hasOpened, !item.failures.isEmpty || hasCoverage, runs.contains(where: { $0 === item }) else { return }
		hasOpened = true
		// The tab in front of the project's frontmost window.
		NSApp.orderedWindows.lazy.compactMap { $0.delegate as? DocumentWindow }
			.first { $0.project === self.project && $0.window.isVisible }?
			.showTestResults()
	}

	private func reload() {
		defer { for handler in onOutcomeChange { handler() } }
		let failed = runs.filter { !$0.failures.isEmpty }
		rows = failed + [coverageRow].compactMap { $0 }
		reloadRows()
		let old = status.stringValue
		let count = runs.flatMap(\.failures).count { $0.failure != nil }
		var parts: [String] = []
		if runs.contains(where: \.isRunning) { parts.append(Strings.testResults.running) }
		if count > 0 { parts.append(Strings.testResults.failedCount(count: count)) }
		if parts.isEmpty {
			if runs.isEmpty {
				parts = [Strings.panel.testsEmpty]
			} else {
				parts = [failed.isEmpty ? Strings.testResults.passed : Strings.testResults.runFailed]
			}
		}
		if let percent = coverageRow?.percent { parts.append(Strings.coverage.total(percent: percent)) }
		// Sentences follow each other, a count without a full stop is set apart.
		status.stringValue = parts.dropFirst().reduce(parts[0]) { $0 + ($0.last?.isPunctuation == true ? " " : " · ") + $1 }
		if status.stringValue != old { NSAccessibility.post(element: status, notification: .valueChanged) }
	}

	// MARK: Opening

	override func openSelected(focusEditor: Bool, record: Bool) {
		if let file = outline.item(atRow: outline.selectedRow) as? CoverageFileItem {
			guard FileManager.default.fileExists(atPath: file.path),
			      let (doc, editor) = open(URL(fileURLWithPath: file.path), from: project, record: record) else { return }
			// The first line no test ran, as the marks have it after later edits.
			let line = doc.text.coverage.filter { !$0.value }.keys.min() ?? 0
			let start = doc.text.rope.offset(ofLine: min(line, doc.text.rope.lineCount - 1))
			return reveal(start..<start, in: editor, focusEditor: focusEditor)
		}
		guard let failure = (outline.item(atRow: outline.selectedRow) as? FailureItem)?.failure,
		      let url = failure.file, let line = failure.line, FileManager.default.fileExists(atPath: url.path),
		      let (doc, editor) = open(url, from: project, record: record) else { return }
		// The file may have become shorter since the run.
		let start = doc.text.rope.byteOffset(of: Position(line: max(line - 1, 0), character: 0), encoding: .utf16)
		reveal(start..<start, in: editor, focusEditor: focusEditor)
	}

	// MARK: Outline

	override var rowCount: Int { rows.count }
	override func row(_ index: Int) -> any ResultRow { rows[index] }

	override func cell(for row: any ResultRow) -> NSView? {
		if let item = row as? CoverageItem {
			let cell = cell("RunRow", icon: true)
			let missing = item.needsExtension ? Strings.coverage.needsExtension : Strings.coverage.missing
			cell.imageView?.image = NSImage(systemSymbolName: item.percent == nil ? "exclamationmark.triangle" : "chart.bar", accessibilityDescription: nil)
			let detail = item.percent.map { Strings.coverage.percent(percent: $0) } ?? missing
			cell.textField?.attributedStringValue = Self.text(Strings.coverage.title, bold: true, detail: "  ·  " + detail)
			cell.toolTip = item.percent == nil ? missing : nil
			cell.setAccessibilityLabel(Strings.coverage.title + ", " + detail)
			return cell
		}
		if let item = row as? CoverageFileItem {
			let count = Strings.coverage.file(percent: item.coverage.percent, covered: item.coverage.covered, total: item.coverage.total)
			let cell = fileCell(path: item.name, count: count)
			cell.setAccessibilityLabel(item.name + ", " + count)
			return cell
		}
		if let run = row as? RunItem {
			let cell = cell("RunRow", icon: true)
			cell.imageView?.image = NSImage(systemSymbolName: "checklist", accessibilityDescription: nil)
			let count = run.failures.count { $0.failure != nil }
			cell.textField?.attributedStringValue = Self.text(
				run.title, bold: true, detail: count > 0 ? "  ·  " + Strings.common.failureCount(count: count) : "")
			cell.toolTip = nil
			cell.setAccessibilityLabel(run.title)
			return cell
		}
		guard let failure = (row as? FailureItem)?.failure else {
			let cell = cell("FailureRow", icon: true)
			_ = Self.showIcon(of: .error, in: cell)
			cell.textField?.attributedStringValue = Self.text(Strings.testResults.runFailed, detail: "")
			cell.toolTip = nil
			cell.setAccessibilityLabel(Strings.testResults.runFailed)
			return cell
		}
		let cell = cell("FailureRow", icon: true)
		_ = Self.showIcon(of: .error, in: cell)
		let message = failure.message.split(separator: "\n").first.map(String.init) ?? ""
		var place = ""
		if let file = failure.file, let line = failure.line { place = file.lastPathComponent + ":" + String(line) }
		// The place before the message, which may be cut off.
		let detail = [place, message].filter { !$0.isEmpty }.map { "  " + $0 }.joined()
		cell.textField?.attributedStringValue = Self.text(failure.name, detail: detail)
		cell.toolTip = failure.message
		cell.setAccessibilityLabel([failure.name, message, place].filter { !$0.isEmpty }.joined(separator: ", "))
		return cell
	}
}
