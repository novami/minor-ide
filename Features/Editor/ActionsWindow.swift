import AppKit
import MinorUI

/// Git › GitHub Actions…: the latest runs of the repository's workflows, read with the user's `gh`. The detail has the jobs with their steps,
/// and of failed ones the errors and the log, where places in files of the project are links.
@MainActor
final class ActionsWindow: ListDetailWindow, NSTextViewDelegate {
	private let root: URL
	private weak var project: Project?
	private var runs: [WorkflowRun] = []
	private var branch: String?
	/// Selected once it is read.
	private var wanted: String?
	private var isLoading = false
	private var loadAgain = false
	private var isUpdating = false
	private var timer: Timer?
	/// The run in the detail, and how many details were asked for.
	private var shown: WorkflowRun?
	private var detailToken = 0
	/// Of finished runs.
	private var known: [(run: WorkflowRun, detail: RunDetail)] = []
	/// Of the shown run.
	private var failures: [RunDetail.JobFailure] = []
	/// Where the links of the detail lead.
	private var targets: [ActionsText.Target] = []
	private lazy var onlyBranch = NSButton(checkboxWithTitle: Strings.actions.onlyBranch, target: self, action: #selector(filter(_:)))
	private lazy var openButton = button(Strings.pullRequests.openInBrowser, #selector(openInBrowser(_:)))
	private lazy var cancelButton = button(Strings.actions.cancelRun.withEllipsis, #selector(cancelRun(_:)))
	private lazy var againButton = button(Strings.actions.runAgain.withEllipsis, #selector(runAgain(_:)))

	init(root: URL, project: Project) {
		self.root = root
		self.project = project
		super.init(title: Strings.actions.title, subtitle: root.lastPathComponent, label: Strings.actions.title, empty: Strings.actions.loading, listWidth: 320)
		detail.delegate = self
		detail.setAccessibilityLabel(Strings.actions.run)
		let refresh = button(Strings.common.refresh, #selector(refresh(_:)))
		layOut(top: onlyBranch, bottom: NSStackView(views: [refresh, openButton, cancelButton, againButton]), divider: 360)
		showSelected()
		reload()
		show()
	}

	/// Selects the latest run of the commit, now or once the runs are read.
	func select(commit: String?) {
		guard let commit else { return }
		wanted = commit
		reload()
	}

	// MARK: The list

	@objc private func filter(_ sender: Any?) { reload() }
	@objc private func refresh(_ sender: Any?) { reload() }

	private func reload() {
		guard !isLoading else { return loadAgain = true }
		timer?.invalidate()
		isLoading = true
		let root = root, isFiltered = onlyBranch.state == .on
		Task {
			let found: Result<[WorkflowRun], GitHubTool.Failure>, tool = await ToolsModel.shared.gitHubTool()
			switch (tool, await ToolsModel.shared.gitTool()) {
			case (.success(let tool), let git?):
				(branch, found) = await Task.detached(priority: .userInitiated) {
					let name = git.run(["branch", "--show-current"], in: root).map { String(decoding: $0.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
					let branch = name.flatMap { $0.isEmpty ? nil : $0 }
					return (branch, tool.workflowRuns(branch: isFiltered ? branch : nil, in: root))
				}.value
			case (.failure(let failure), _): found = .failure(failure)
			default: found = .failure(.notInstalled)
			}
			isLoading = false
			finish(found)
		}
	}

	private func finish(_ found: Result<[WorkflowRun], GitHubTool.Failure>) {
		onlyBranch.title = branch.map { Strings.actions.onlyBranchNamed(branch: $0) } ?? Strings.actions.onlyBranch
		onlyBranch.isEnabled = branch != nil || onlyBranch.state == .on
		switch found {
		case .success(let runs): show(runs)
		case .failure(let failure):
			// The runs read before stay when GitHub does not answer for once.
			if runs.isEmpty { emptyLabel.stringValue = Self.message(failure) }
			emptyLabel.isHidden = !runs.isEmpty
		}
		if loadAgain {
			loadAgain = false
			return reload()
		}
		schedule()
	}

	func show(_ found: [WorkflowRun]) {
		emptyLabel.stringValue = Strings.actions.none
		emptyLabel.isHidden = !found.isEmpty
		let old = selected?.id
		if found != runs {
			isUpdating = true
			runs = found
			table.reloadData()
			let row = old.flatMap { id in runs.firstIndex { $0.id == id } } ?? 0
			if runs.isEmpty { table.deselectAll(nil) } else { table.selectRowIndexes([row], byExtendingSelection: false) }
			isUpdating = false
		}
		if let commit = wanted, let row = runs.firstIndex(where: { $0.commit == commit && $0.state == .failed }) ?? runs.firstIndex(where: { $0.commit == commit }) {
			isUpdating = true
			table.selectRowIndexes([row], byExtendingSelection: false)
			table.scrollRowToVisible(row)
			isUpdating = false
		}
		wanted = nil
		showSelected()
	}

	/// Asks again sooner while something runs. Nobody looks at a covered window.
	private func schedule() {
		timer?.invalidate()
		guard window.isVisible else { return }
		timer = Timer.scheduledTimer(withTimeInterval: runs.contains { !$0.state.isFinished } ? 15 : 60, repeats: false) { [weak self] _ in
			MainActor.assumeIsolated {
				guard let self else { return }
				if self.window.occlusionState.contains(.visible) { self.reload() } else { self.schedule() }
			}
		}
	}

	override func windowWillClose(_ notification: Notification) {
		timer?.invalidate()
		detailToken += 1
		super.windowWillClose(notification)
	}

	static func message(_ failure: GitHubTool.Failure) -> String {
		switch failure {
		case .notInstalled: Strings.actions.notInstalled
		case .message(let said): said.isEmpty ? Strings.actions.failed : said
		}
	}

	private var selected: WorkflowRun? { runs.indices.contains(table.selectedRow) ? runs[table.selectedRow] : nil }

	override var rowCount: Int { runs.count }

	override func cell(row: Int) -> NSView? {
		let run = runs[row]
		let title = NSTextField(labelWithString: run.title), info = NSTextField(labelWithString: "")
		title.font = MinorMetrics.twoLineList.font
		info.font = MinorMetrics.detailFont
		info.textColor = .secondaryLabelColor
		info.stringValue = [run.workflow, run.branch, run.started.map { Self.dateFormat.string(from: $0) } ?? "", ActionsText.duration(run.duration)]
			.filter { !$0.isEmpty }.joined(separator: "  ·  ")
		for line in [title, info] { line.lineBreakMode = .byTruncatingTail }
		let lines = NSStackView(views: [title, info])
		lines.orientation = .vertical
		lines.alignment = .leading
		lines.spacing = 1
		let icon = NSImageView(image: Self.icon(run.state) ?? NSImage())
		icon.contentTintColor = Self.color(run.state)
		icon.setContentHuggingPriority(.required, for: .horizontal)
		icon.setContentCompressionResistancePriority(.required, for: .horizontal)
		icon.toolTip = Self.name(run.state)
		let stack = NSStackView(views: [icon, lines])
		stack.spacing = 7
		let cell = Self.cell(stack, textField: title)
		cell.toolTip = run.title
		cell.setAccessibilityLabel([Self.name(run.state), run.title, info.stringValue].joined(separator: ", "))
		return cell
	}

	// MARK: States

	static func name(_ state: WorkflowRun.State) -> String {
		switch state {
		case .waiting: Strings.actions.waiting
		case .running: Strings.actions.running
		case .passed: Strings.actions.passed
		case .failed: Strings.actions.failedState
		case .cancelled: Strings.actions.cancelled
		case .skipped: Strings.actions.skipped
		}
	}

	static func icon(_ state: WorkflowRun.State) -> NSImage? {
		let symbol = switch state {
		case .waiting: "clock"
		case .running: "circle.dotted"
		case .passed: "checkmark.circle.fill"
		case .failed: "xmark.circle.fill"
		case .cancelled: "slash.circle"
		case .skipped: "minus.circle"
		}
		return NSImage(systemSymbolName: symbol, accessibilityDescription: name(state))
	}

	static func color(_ state: WorkflowRun.State) -> NSColor {
		switch state {
		case .waiting, .cancelled, .skipped: .secondaryLabelColor
		case .running: .systemOrange
		case .passed: .systemGreen
		case .failed: .systemRed
		}
	}

	// MARK: The detail

	override func showSelected() {
		guard !isUpdating else { return }
		openButton.isEnabled = selected?.url != nil
		cancelButton.isEnabled = selected.map { !$0.state.isFinished } ?? false
		againButton.isEnabled = selected?.state.isFinished ?? false
		guard let run = selected else {
			shown = nil
			detailToken += 1
			targets = []
			return clearDetail()
		}
		// The steps of a run that goes on change without it.
		if run == shown, run.state.isFinished { return }
		let isSame = run.id == shown?.id && run.attempt == shown?.attempt
		shown = run
		detailToken += 1
		if let detail = known.first(where: { $0.run == run })?.detail { return show(detail, of: run, keepsPlace: isSame) }
		if !isSame { show(RunDetail(isLoading: true), of: run, keepsPlace: false) }
		let token = detailToken, root = root
		Task {
			// Going through the list with the arrow keys asks only for the run where it ends.
			if !isSame { try? await Task.sleep(for: .milliseconds(200)) }
			guard token == detailToken else { return }
			guard case .success(let tool) = await ToolsModel.shared.gitHubTool(), let git = await ToolsModel.shared.gitTool() else {
				show(RunDetail(failure: Strings.actions.notInstalled), of: run, keepsPlace: isSame)
				return shown = nil
			}
			let jobs = await Task.detached(priority: .userInitiated) { tool.jobs(of: run, in: root) }.value
			guard token == detailToken else { return }
			switch jobs {
			case .failure(let failure):
				show(RunDetail(failure: Self.message(failure)), of: run, keepsPlace: isSame)
				shown = nil // read again with the list
			case .success(let jobs):
				let hasLog = jobs.contains { $0.state == .failed }
				if !isSame || !hasLog { show(RunDetail(jobs: jobs, isLoading: hasLog), of: run, keepsPlace: isSame) }
				var detail = RunDetail(jobs: jobs)
				if hasLog {
					// While the rest of the run goes on, the log of a failed job stays the same.
					detail = await RunDetail.read(jobs, known: isSame ? failures : [], tool: tool, git: git, in: root)
					guard token == detailToken else { return }
					failures = detail.failures
					show(detail, of: run, keepsPlace: isSame)
				}
				if run.state.isFinished, !detail.failures.contains(where: { $0.log == nil }) { known = [(run, detail)] + known.prefix(9) }
			}
		}
	}

	func show(_ detail: RunDetail, of run: WorkflowRun, keepsPlace: Bool) {
		let made = ActionsText.make(run, detail)
		targets = made.targets
		guard made.text.string != self.detail.string || !keepsPlace else { return }
		let place = self.detail.visibleRect.origin
		self.detail.textStorage?.setAttributedString(made.text)
		if keepsPlace { self.detail.scroll(place) } else { self.detail.scrollToBeginningOfDocument(nil) }
	}

	func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
		guard let index = (link as? URL).flatMap({ Int($0.lastPathComponent) }), targets.indices.contains(index) else { return true }
		switch targets[index] {
		case .log(let range):
			detail.scrollRangeToVisible(range)
			detail.showFindIndicator(for: range)
		case .file(let path, let line):
			let url = root.appendingPathComponent(path)
			guard let project, project.containsResolved(url), FileManager.default.fileExists(atPath: url.path) else {
				NSSound.beep()
				return true
			}
			(NSApp.delegate as? AppDelegate)?.open(url, line: line.map { $0 - 1 }, from: project)
		}
		return true
	}

	/// The start of the detail and its links, the first file is opened.
	func printForSnapshot() {
		print("runs:", runs.count, "links:", targets.count, "\n" + detail.string.prefix(3000))
		guard let at = targets.firstIndex(where: { if case .file = $0 { true } else { false } }) else { return }
		print("opens:", targets[at])
		_ = textView(detail, clickedOnLink: URL(fileURLWithPath: "/\(at)"), at: 0)
	}

	// MARK: Commands

	@objc private func openInBrowser(_ sender: Any?) { selected?.url.map { _ = NSWorkspace.shared.open($0) } }

	@objc private func runAgain(_ sender: Any?) {
		guard let run = selected, run.state.isFinished else { return }
		let alert = NSAlert()
		alert.messageText = Strings.actions.runAgainQuestion(workflow: run.workflow)
		alert.informativeText = Strings.actions.runAgainDetail
		let hasFailed = run.state == .failed || run.state == .cancelled
		if hasFailed { alert.addButton(withTitle: Strings.actions.failedJobs) }
		alert.addButton(withTitle: Strings.actions.allJobs)
		alert.addButton(withTitle: Strings.common.cancel)
		// Return must not start a deployment by mistake.
		for button in alert.buttons.dropLast() { button.keyEquivalent = "" }
		alert.buttons.last?.keyEquivalent = "\r"
		alert.beginSheetModal(for: window) { [weak self] response in
			guard let self, response.rawValue < NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + alert.buttons.count - 1 else { return }
			let onlyFailed = hasFailed && response == .alertFirstButtonReturn
			perform({ $0.runAgain(run, onlyFailed: onlyFailed, in: $1) }, success: { [weak self] in
				guard let self else { return }
				project?.runWatch.follow(run.commit, in: root)
			})
		}
	}

	@objc private func cancelRun(_ sender: Any?) {
		guard let run = selected, !run.state.isFinished else { return }
		Task {
			guard await RemoteFiles.ask(Strings.actions.cancelQuestion(workflow: run.workflow), detail: Strings.actions.cancelDetail,
			                            button: Strings.actions.cancelRun, over: window) else { return }
			perform { $0.cancel(run, in: $1) }
		}
	}

	private func perform(_ command: @escaping @Sendable (GitHubTool, URL) -> Result<Data, GitHubTool.Failure>, success: (() -> Void)? = nil) {
		let root = root
		againButton.isEnabled = false
		cancelButton.isEnabled = false
		Task {
			let result: Result<Data, GitHubTool.Failure>
			switch await ToolsModel.shared.gitHubTool() {
			case .success(let tool): result = await Task.detached(priority: .userInitiated) { command(tool, root) }.value
			case .failure(let failure): result = .failure(failure)
			}
			switch result {
			case .success:
				success?()
				// GitHub tells the new state only after a while.
				try? await Task.sleep(for: .seconds(2))
			case .failure(let failure):
				let alert = NSAlert()
				alert.messageText = Self.message(failure)
				await alert.beginSheetModal(for: window)
			}
			shown = nil
			if window.isVisible { reload() }
		}
	}
}

/// What the window shows of a run besides its row.
nonisolated struct RunDetail: Sendable {
	struct JobFailure: Sendable {
		let job: WorkflowJob
		let annotations: [WorkflowAnnotation]
		/// Nil when it could not be read, as after GitHub deleted it.
		let log: RunLog?
		/// What GitHub said instead of the log.
		var message = ""
	}

	/// A matrix may fail as a whole, each job is one more download.
	static let mostJobs = 5

	var jobs: [WorkflowJob] = []
	var failures: [JobFailure] = []
	/// The files of the repository, for the places in annotations.
	var files = RunFiles([])
	var isLoading = false
	var failure: String?

	/// Reads the logs of the failed jobs except the `known` ones.
	static func read(_ jobs: [WorkflowJob], known: [JobFailure], tool: GitHubTool, git: GitTool, in root: URL) async -> RunDetail {
		let files = await Task.detached(priority: .userInitiated) {
			RunFiles((git.run(["ls-files", "-z"], in: root)?.stdout ?? Data()).split(separator: 0).map { String(decoding: $0, as: UTF8.self) })
		}.value
		let failed = jobs.filter { $0.state == .failed }.prefix(mostJobs)
		let read = await withTaskGroup(of: (Int, JobFailure).self) { group in
			for (at, job) in failed.enumerated() {
				let old = known.first { $0.job.id == job.id && $0.log != nil }
				group.addTask(priority: .userInitiated) {
					if let old { return (at, old) }
					let annotations = tool.annotations(of: job, in: root)
					switch tool.failedLog(of: job, in: root) {
					case .success(let data): return (at, JobFailure(job: job, annotations: annotations, log: RunLog(data, files: files)))
					case .failure(let failure):
						let said = if case .message(let text) = failure { text } else { "" }
						return (at, JobFailure(job: job, annotations: annotations, log: nil, message: said))
					}
				}
			}
			var all: [(Int, JobFailure)] = []
			for await one in group { all.append(one) }
			return all.sorted { $0.0 < $1.0 }.map(\.1)
		}
		return RunDetail(jobs: jobs, failures: read, files: files)
	}
}

/// The text of the detail with its links.
@MainActor
enum ActionsText {
	enum Target: Equatable {
		case file(path: String, line: Int?)
		/// A line of the log further down.
		case log(NSRange)
	}

	private static let mostErrors = 50

	static func duration(_ seconds: TimeInterval?) -> String {
		guard let seconds else { return "" }
		return Duration.seconds(seconds.rounded()).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))
	}

	static func make(_ run: WorkflowRun, _ detail: RunDetail) -> (text: NSAttributedString, targets: [Target]) {
		let out = NSMutableAttributedString()
		var targets: [Target] = []
		let plain = NSFont.systemFont(ofSize: 13), small = NSFont.systemFont(ofSize: 12), code = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
		let wrapped = NSMutableParagraphStyle()
		wrapped.headIndent = 16
		func add(_ text: String, _ font: NSFont = plain, _ color: NSColor = .labelColor) {
			out.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: wrapped]))
		}
		func heading(_ text: String) { add("\n" + text + "\n", .systemFont(ofSize: 13, weight: .semibold)) }
		func link(_ range: NSRange, to target: Target) {
			// Only the number counts, the link never leaves the window.
			out.addAttribute(.link, value: URL(fileURLWithPath: "/\(targets.count)"), range: range)
			targets.append(target)
		}
		func add(_ line: RunLog.Line) {
			let start = out.length
			let color: NSColor = switch line.kind {
			case .error: .systemRed
			case .warning: .systemOrange
			case .command: .secondaryLabelColor
			case .plain, .heading: .labelColor
			}
			add(line.text, line.kind == .heading ? .monospacedSystemFont(ofSize: 12, weight: .semibold) : code, color)
			for place in line.places { link(NSRange(location: start + place.range.location, length: place.range.length), to: .file(path: place.path, line: place.line)) }
			add("\n", code)
		}
		func state(_ state: WorkflowRun.State) {
			let mark = switch state {
			case .waiting: "◌"
			case .running: "●"
			case .passed: "✓"
			case .failed: "✗"
			case .cancelled: "⊘"
			case .skipped: "–"
			}
			add(mark + " ", .monospacedSystemFont(ofSize: 13, weight: .bold), ActionsWindow.color(state))
		}

		add(run.title + "\n", .systemFont(ofSize: 15, weight: .semibold))
		add([run.workflow, run.event, run.branch, String(run.commit.prefix(8)), run.attempt > 1 ? Strings.actions.attempt(number: run.attempt) : "",
		     ActionsWindow.name(run.state), duration(run.duration)].filter { !$0.isEmpty }.joined(separator: "  ·  ") + "\n", small, .secondaryLabelColor)
		if let failure = detail.failure { add("\n" + failure + "\n") }

		// GitHub starts no job of a workflow that it cannot read.
		if detail.jobs.isEmpty, run.state == .failed, !detail.isLoading, detail.failure == nil { add("\n" + Strings.actions.noJobs + "\n") }
		if !detail.jobs.isEmpty { heading(Strings.actions.jobs) }
		for job in detail.jobs {
			state(job.state)
			add(job.name)
			add("  " + (job.duration == nil || job.state == .skipped || !job.state.isFinished ? ActionsWindow.name(job.state) : duration(job.duration)) + "\n", small, .secondaryLabelColor)
			// The steps of a job that went well say nothing new.
			guard job.state == .failed || job.state == .running else { continue }
			for step in job.steps where step.state != .skipped {
				add("      ")
				state(step.state)
				add(step.name, small)
				add((step.state.isFinished ? "  " + duration(step.duration) : "") + "\n", small, .secondaryLabelColor)
			}
		}

		// The errors come first and lead to the log below, whose places are known only once it is written.
		var jumps: [(range: NSRange, job: Int, text: String)] = []
		for (at, failure) in detail.failures.enumerated() {
			let reported = Set(failure.annotations.map { firstLine($0.message) })
			let errors = (failure.log?.errors ?? []).filter { !reported.contains($0.text) && (failure.annotations.isEmpty || !$0.text.hasPrefix(RunLog.exitCode)) }
			guard !failure.annotations.isEmpty || !errors.isEmpty else { continue }
			heading(Strings.actions.errors(job: failure.job.name))
			for annotation in failure.annotations.prefix(mostErrors) {
				if let path = annotation.path {
					let place = path + (annotation.line.map { ":\($0)" } ?? ""), start = out.length
					add(place, code)
					if let own = detail.files.path(of: path) { link(NSRange(location: start, length: (place as NSString).length), to: .file(path: own, line: annotation.line)) }
					add("  ", code)
				}
				add(annotation.message.trimmingCharacters(in: .whitespacesAndNewlines) + "\n", code, .systemRed)
			}
			for error in errors.prefix(mostErrors) {
				jumps.append((NSRange(location: out.length, length: 1), at, error.text))
				add("↓ ", code)
				add(error)
			}
			let more = max(0, failure.annotations.count - mostErrors) + max(0, errors.count - mostErrors)
			if more > 0 { add("… +\(more)\n", small, .secondaryLabelColor) }
		}
		if detail.isLoading { add("\n" + Strings.actions.loadingLog + "\n", small, .secondaryLabelColor) }

		for (at, failure) in detail.failures.enumerated() {
			heading(Strings.actions.log(job: failure.job.name))
			guard let log = failure.log else {
				add((failure.message.isEmpty ? Strings.actions.noLog : failure.message) + "\n", small, .secondaryLabelColor)
				continue
			}
			if log.omitted > 0 { add(Strings.actions.omitted(count: log.omitted) + "\n", small, .secondaryLabelColor) }
			var open = Dictionary(jumps.filter { $0.job == at }.map { ($0.text, $0.range) }, uniquingKeysWith: { first, _ in first })
			for line in log.lines {
				let start = out.length
				add(line)
				if line.kind == .error, let from = open.removeValue(forKey: line.text) {
					link(from, to: .log(NSRange(location: start, length: (line.text as NSString).length)))
					out.addAttribute(.toolTip, value: Strings.actions.showInLog, range: from)
				}
			}
		}
		let left = detail.jobs.count { $0.state == .failed } - detail.failures.count
		if left > 0, !detail.isLoading { add("\n" + Strings.actions.moreJobs(count: left) + "\n", small, .secondaryLabelColor) }
		return (out, targets)
	}

	private static func firstLine(_ text: String) -> String { String(text.prefix { !$0.isNewline }) }
}
