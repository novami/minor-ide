import Foundation

/// How the project's files differ from the last commit, for their colours in the tree. Read again
/// after changes on disk, never in Restricted Mode.
@MainActor
final class GitFileKinds {
	private unowned let project: Project
	/// By the path in the project.
	private var kinds: [String: GitChange.Kind] = [:]
	private var isScheduled = false
	private var isRunning = false
	private var runAgain = false
	/// The next reading waits longer in a repository where one takes long.
	private var pause: TimeInterval = 0.5
	/// Called for every tree when a colour changed.
	var onChange: [() -> Void] = []

	init(project: Project) { self.project = project }

	/// Of a file open in an editor with its unsaved changes, so it matches its tab.
	func kind(of file: URL) -> GitChange.Kind? {
		guard project.isTrusted, let path = project.paths.relative(file.path) else { return nil }
		return FileDocument.document(for: file)?.text.gitKind ?? kinds[path]
	}

	/// Reads the state once per burst of events.
	func refresh() {
		guard project.gitHead != nil else { return set([:]) }
		guard !isRunning else { return runAgain = true }
		guard !isScheduled else { return }
		isScheduled = true
		DispatchQueue.main.asyncAfter(deadline: .now() + pause) { [weak self] in
			self?.isScheduled = false
			self?.read()
		}
	}

	private func read() {
		isRunning = true
		let folder = project.url
		Task { [weak self] in
			let git = await ToolsModel.shared.gitTool()
			guard let self else { return }
			let started = Date()
			let found = project.gitHead == nil ? nil : await Task.detached(priority: .utility) { () -> [String: GitChange.Kind]? in
				// A repository around the project was never trusted.
				guard let git, let root = git.repositoryRoot(of: folder), GitPanel.isInside(root, folder),
				      let status = try? git.status(in: root).get() else { return nil }
				return Dictionary(status.changes.map { ($0.path, $0.kind) }) { first, _ in first }
			}.value
			pause = min(30, max(0.5, Date().timeIntervalSince(started) * 5))
			isRunning = false
			if project.gitHead == nil { set([:]) } else if let found { set(found) }
			if runAgain {
				runAgain = false
				refresh()
			}
		}
	}

	private func set(_ found: [String: GitChange.Kind]) {
		guard found != kinds else { return }
		kinds = found
		for handler in onChange { handler() }
	}
}
