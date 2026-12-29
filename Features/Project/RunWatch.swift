import Foundation

/// Follows the runs of GitHub Actions for a pushed commit, for the status bar. It asks GitHub only after a push until they finish,
/// and says nothing without `gh` or a connection.
@MainActor
final class RunWatch {
	/// What the runs come to, nil without any or once seen.
	private(set) var state: WorkflowRun.State?
	private(set) var commit: String?
	/// The workflows, each with its state.
	private(set) var names: [String] = []
	var onChange: [() -> Void] = []
	private let isAllowed: () -> Bool
	private var task: Task<Void, Never>?

	init(isAllowed: @escaping () -> Bool) { self.isAllowed = isAllowed }

	/// `revision` was pushed just now from the repository `root`, or its runs were started again.
	func follow(_ revision: String, in root: URL) {
		stop()
		let started = Date()
		task = Task { [weak self] in
			guard case .success(let tool) = await ToolsModel.shared.gitHubTool(), let git = await ToolsModel.shared.gitTool() else { return }
			let commit = await Task.detached(priority: .utility) { Self.commit(revision, in: root, git: git) }.value
			guard let commit else { return }
			var failures = 0, pause = 5.0
			while failures < 5 {
				try? await Task.sleep(for: .seconds(pause))
				guard !Task.isCancelled, self?.isAllowed() == true else { return }
				let found = await Task.detached(priority: .utility) { tool.workflowRuns(commit: commit, limit: 30, in: root) }.value
				guard !Task.isCancelled, let self else { return }
				let elapsed = Date().timeIntervalSince(started)
				pause = elapsed > 1200 ? 60 : 15
				guard case .success(let runs) = found else {
					failures += 1
					continue
				}
				failures = 0
				let next = Self.next(runs, pushed: started, elapsed: elapsed)
				show(next.state, commit: commit, names: next.runs.map { $0.workflow + ": " + ActionsWindow.name($0.state) })
				if !next.goesOn { break }
			}
			guard !Task.isCancelled else { return }
			// Nothing to do about these, so they do not stay.
			if self?.state != .failed {
				if self?.state?.isFinished == true { try? await Task.sleep(for: .seconds(300)) }
				if !Task.isCancelled { self?.show(nil) }
			}
		}
	}

	/// What to show and whether to ask again. Runs that finished before the push do not count, as when there was nothing to push.
	nonisolated static func next(_ all: [WorkflowRun], pushed: Date, elapsed: TimeInterval) -> (state: WorkflowRun.State?, runs: [WorkflowRun], goesOn: Bool) {
		// The clocks may differ a little.
		let runs = all.filter { !$0.state.isFinished || ($0.started ?? .distantPast) > pushed.addingTimeInterval(-60) }
		let mayCome = elapsed < 60, isOpen = runs.contains { !$0.state.isFinished }
		var state = WorkflowRun.State.whole(runs.map(\.state))
		// One workflow is through, others may start only now.
		if mayCome, state == .passed || state == .skipped { state = .running }
		return (state == .skipped ? .passed : state, runs, elapsed < 4 * 3600 && (isOpen || mayCome))
	}

	/// Nil without workflows, then GitHub is not asked at all.
	nonisolated private static func commit(_ revision: String, in root: URL, git: GitTool) -> String? {
		let files = (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(".github/workflows").path)) ?? []
		guard files.contains(where: { $0.hasSuffix(".yml") || $0.hasSuffix(".yaml") }),
		      let output = git.run(["rev-parse", "--verify", "--quiet", revision], in: root), output.status == 0 else { return nil }
		return String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
	}

	/// The user looked at them: what finished goes away.
	func seen() {
		if state?.isFinished == true { stop() }
	}

	func stop() {
		task?.cancel()
		task = nil
		show(nil)
	}

	func show(_ state: WorkflowRun.State?, commit: String? = nil, names: [String] = []) {
		guard state != self.state || names != self.names else { return }
		(self.state, self.commit, self.names) = (state, commit, names)
		for tell in onChange { tell() }
	}
}
