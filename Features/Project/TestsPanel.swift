import AppKit
import MinorUI

/// Tests: a section of the bottom panel with the failed tests of the last test run, by
/// command. Selecting one shows its line, Return or a double click also moves the focus there.
@MainActor
final class TestsPanel: ResultsPanel {
	private let project: Project

	private final class RunItem: ResultRow {
		let title: String
		var isRunning = true
		var failures: [FailureItem] = []
		init(_ title: String) { self.title = title }
		var childCount: Int { failures.count }
		func child(_ index: Int) -> any ResultRow { failures[index] }
	}

	private final class FailureItem: ResultRow {
		/// Nil for a run that failed without naming a test.
		let failure: TestFailure?
		init(_ failure: TestFailure?) { self.failure = failure }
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
	private var rows: [RunItem] = []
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
		reload()
	}

	/// Starts a test command in the terminal and lists its failures when it ends.
	func run(_ command: ProjectRun.Command, in terminal: ProjectTerminal, environment: [String: String]) {
		let report = TemporaryFiles.url()
		let item = RunItem(command.title)
		runs.append(item)
		reload()
		let root = project.url
		// A container writes the report into its own temporary folder. It is fetched afterwards.
		let remote = command.container.map { _ in "/tmp/" + report.lastPathComponent }
		let started = command.reporting(to: remote.map { URL(fileURLWithPath: $0) } ?? report).contained()
		terminal.run(started, environment: environment) { [weak self] status in
			guard let status else {
				// The tab was closed or taken over: nothing to say about this run.
				try? FileManager.default.removeItem(at: report)
				if let container = command.container, let remote {
					Task.detached { container.remove(remote, environment: environment) }
				}
				self?.runs.removeAll { $0 === item }
				self?.reload()
				return
			}
			Task { [weak self] in
				let failures = await Task.detached {
					defer { try? FileManager.default.removeItem(at: report) }
					if let container = command.container, let remote {
						container.fetch(remote, to: report, environment: environment)
					}
					return TestReport.failures(of: command, report: report, root: root)
				}.value
				self?.finish(item, failures ?? [], status: status)
			}
		}
	}

	private func finish(_ item: RunItem, _ failures: [TestFailure], status: Int32) {
		item.isRunning = false
		item.failures = failures.map(FailureItem.init)
		// A run that failed without naming a test (a fatal error, no tests) must not look passed.
		if failures.isEmpty, status != 0 { item.failures = [FailureItem(nil)] }
		reload()
		guard !hasOpened, !item.failures.isEmpty, runs.contains(where: { $0 === item }) else { return }
		hasOpened = true
		// The tab in front of the project's frontmost window.
		NSApp.orderedWindows.lazy.compactMap { $0.delegate as? DocumentWindow }
			.first { $0.project === self.project && $0.window.isVisible }?
			.showTestResults()
	}

	private func reload() {
		defer { for handler in onOutcomeChange { handler() } }
		rows = runs.filter { !$0.failures.isEmpty }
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
				parts = [rows.isEmpty ? Strings.testResults.passed : Strings.testResults.runFailed]
			}
		}
		status.stringValue = parts.joined(separator: " ")
		if status.stringValue != old { NSAccessibility.post(element: status, notification: .valueChanged) }
	}

	// MARK: Opening

	override func openSelected(focusEditor: Bool, record: Bool) {
		guard let failure = (outline.item(atRow: outline.selectedRow) as? FailureItem)?.failure,
		      let url = failure.file, let line = failure.line, FileManager.default.fileExists(atPath: url.path),
		      let (doc, editor) = open(url, from: project, record: record) else { return }
		// The file may have become shorter since the run.
		let start = doc.text.rope.byteOffset(of: Position(line: max(line - 1, 0), character: 0),
		                                     encoding: project.languageServers.positionEncoding)
		reveal(start..<start, in: editor, focusEditor: focusEditor)
	}

	// MARK: Outline

	override var rowCount: Int { rows.count }
	override func row(_ index: Int) -> any ResultRow { rows[index] }

	override func cell(for row: any ResultRow) -> NSView? {
		if let run = row as? RunItem {
			let cell = cell("RunRow", icon: true)
			cell.imageView?.image = NSImage(systemSymbolName: "checklist", accessibilityDescription: nil)
			let count = run.failures.count { $0.failure != nil }
			cell.textField?.attributedStringValue = Self.text(
				run.title, bold: true, detail: count > 0 ? "  ·  " + Strings.common.failureCount(count: count) : "")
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
