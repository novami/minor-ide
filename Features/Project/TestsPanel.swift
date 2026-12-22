import AppKit
import MinorUI

/// Tests: a section of the bottom panel with the failed tests of the last test run, by
/// command. Selecting one shows its line, Return or a double click also moves the focus there.
@MainActor
final class TestsPanel: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
	let view = NSView()
	private let project: Project
	private let status = NSTextField(labelWithString: "")
	private let outline = ResultsOutline()

	private final class RunItem {
		let title: String
		var isRunning = true
		var failures: [FailureItem] = []
		init(_ title: String) { self.title = title }
	}

	private final class FailureItem {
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
		super.init()
		build()
		reload()
	}

	private func build() {
		status.textColor = .secondaryLabelColor
		status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		status.lineBreakMode = .byTruncatingTail
		status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		let column = NSTableColumn(identifier: .init("failure"))
		outline.addTableColumn(column)
		outline.outlineTableColumn = column
		outline.headerView = nil
		outline.style = .plain
		MinorMetrics.list.apply(to: outline)
		outline.dataSource = self
		outline.delegate = self
		outline.target = self
		outline.action = #selector(rowClicked(_:))
		outline.doubleAction = #selector(rowOpened(_:))
		outline.onReturn = { [weak self] in self?.openSelected(focusEditor: true) }
		outline.setAccessibilityLabel(Strings.panel.tests)
		let scroll = NSScrollView()
		scroll.documentView = outline
		scroll.hasVerticalScroller = true
		scroll.autohidesScrollers = true
		scroll.drawsBackground = false
		for v in [status, scroll] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			view.addSubview(v)
		}
		NSLayoutConstraint.activate([
			status.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
			status.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
			status.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -8),
			scroll.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 6),
			scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
			scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
			scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
		])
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

	/// Puts the keyboard focus on the list.
	func focus() { view.window?.makeFirstResponder(outline) }

	private func reload() {
		defer { for handler in onOutcomeChange { handler() } }
		rows = runs.filter { !$0.failures.isEmpty }
		outline.reloadData()
		outline.expandItem(nil, expandChildren: true)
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

	@objc private func rowClicked(_ sender: Any?) {
		guard outline.clickedRow >= 0 else { return }
		openSelected(focusEditor: false)
	}

	@objc private func rowOpened(_ sender: Any?) { openSelected(focusEditor: true) }

	func outlineViewSelectionDidChange(_ notification: Notification) {
		if NSApp.currentEvent?.type == .keyDown { openSelected(focusEditor: false, record: false) }
	}

	private func openSelected(focusEditor: Bool, record: Bool = true) {
		guard let failure = (outline.item(atRow: outline.selectedRow) as? FailureItem)?.failure,
		      let url = failure.file, let line = failure.line, FileManager.default.fileExists(atPath: url.path),
		      let app = NSApp.delegate as? AppDelegate else { return }
		if record { (view.window?.delegate as? DocumentWindow)?.recordJump() }
		app.open(url, from: project)
		guard let doc = FileDocument.document(for: url),
		      let editor = doc.text.views.first(where: { $0.window?.isKeyWindow == true }) ?? doc.text.views.first else { return }
		// The file may have become shorter since the run.
		let rope = doc.text.rope
		let start = rope.byteOffset(of: Position(line: max(line - 1, 0), character: 0),
		                            encoding: project.languageServers.positionEncoding)
		editor.reveal(start..<start)
		if focusEditor {
			editor.window?.makeFirstResponder(editor)
		} else {
			DispatchQueue.main.async { [weak self] in
				guard let self, let window = view.window else { return }
				window.makeFirstResponder(outline)
			}
		}
	}

	// MARK: Outline

	func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
		if item == nil { return rows.count }
		return (item as? RunItem)?.failures.count ?? 0
	}

	func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
		if let run = item as? RunItem { return run.failures[index] }
		return rows[index]
	}

	func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { item is RunItem }

	func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
		let id = NSUserInterfaceItemIdentifier(item is RunItem ? "RunRow" : "FailureRow")
		let cell = outlineView.makeView(withIdentifier: id, owner: self) as? NSTableCellView ?? FindInFiles.cell(id, icon: true)
		let font = MinorMetrics.list.font
		let secondary: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
		if let run = item as? RunItem {
			cell.imageView?.image = NSImage(systemSymbolName: "checklist", accessibilityDescription: nil)
			let text = NSMutableAttributedString(string: run.title,
			                                     attributes: [.font: MinorMetrics.list.boldFont])
			let count = run.failures.count { $0.failure != nil }
			if count > 0 { text.append(NSAttributedString(string: "  ·  " + Strings.common.failureCount(count: count), attributes: secondary)) }
			cell.textField?.attributedStringValue = text
			cell.toolTip = nil
			cell.setAccessibilityLabel(run.title)
		} else if let item = item as? FailureItem {
			let (symbol, label) = HoverController.severitySymbol(.error)
			let color = EditorDiagnostic(range: 0..<0, severity: .error, message: "").color
			cell.imageView?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
				.withSymbolConfiguration(.init(paletteColors: [color]))
			let failure = item.failure
			let name = failure?.name ?? Strings.testResults.runFailed
			let message = failure?.message.split(separator: "\n").first.map(String.init) ?? ""
			let text = NSMutableAttributedString(string: name, attributes: [.font: font])
			var detail = message.isEmpty ? "" : "  " + message
			var place = ""
			if let file = failure?.file, let line = failure?.line { place = file.lastPathComponent + ":" + String(line) }
			// The place before the message, which may be cut off.
			if !place.isEmpty { detail = "  " + place + detail }
			text.append(NSAttributedString(string: detail, attributes: secondary))
			cell.textField?.attributedStringValue = text
			cell.toolTip = failure?.message
			cell.setAccessibilityLabel([name, message, place].filter { !$0.isEmpty }.joined(separator: ", "))
		}
		return cell
	}
}
