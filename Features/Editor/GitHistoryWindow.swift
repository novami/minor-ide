import AppKit

/// Git › History…: the commits that changed a file, newest first, with the change of the
/// selected one. Shown for the file open in the editor. Git › Repository History… lists all
/// the commits of the repository the file is in.
@MainActor
final class GitHistoryWindow: ListDetailWindow {
	private let file: URL
	private let wholeRepository: Bool
	private(set) var commits: [GitCommit] = []
	/// How many commits one step reads. Scrolling to the end of the list reads the next step.
	private let pageSize: Int
	private var hasMore = false
	private var loadingMore = false
	private var git: GitTool?
	private var root: URL?
	private var path: String?
	/// Uploads need its servers, only the history of a repository offers them.
	private weak var project: Project?
	/// The file as of the selected commit, for the history of a file.
	private(set) var blameWindow: GitBlameWindow?
	private lazy var blame = button(Strings.git.blame, #selector(showBlame(_:)))
	private lazy var upload = button(Strings.server.uploadCommit.withEllipsis, #selector(uploadCommit(_:)))

	init(file: URL, wholeRepository: Bool = false, project: Project? = nil, pageSize: Int = 300) {
		self.project = project
		self.pageSize = pageSize
		self.file = file
		self.wholeRepository = wholeRepository
		super.init(title: wholeRepository ? Strings.git.repositoryHistory : file.lastPathComponent,
		           subtitle: wholeRepository ? "" : Strings.git.history, label: Strings.git.history,
		           empty: wholeRepository ? Strings.git.noRepositoryHistory : Strings.git.noHistory, listWidth: 240)
		emptyLabel.isHidden = true
		upload.isEnabled = false
		blame.isEnabled = false
		layOut(bottom: !wholeRepository ? blame : project == nil ? nil : upload, divider: 320)
		show()
		load()
	}

	/// The path of `file` inside the repository containing it.
	nonisolated static func repositoryPath(of file: URL, root: URL) -> String? {
		let base = root.resolvingSymlinksInPath().path + "/"
		let full = file.resolvingSymlinksInPath().path
		return full.hasPrefix(base) ? String(full.dropFirst(base.count)) : nil
	}

	private func load() {
		let file = file, wholeRepository = wholeRepository, limit = pageSize
		Task {
			guard let git = await ToolsModel.shared.gitTool() else { return }
			let found = await Task.detached(priority: .userInitiated) { () -> (URL, String?, [GitCommit])? in
				guard let root = git.repositoryRoot(of: file.deletingLastPathComponent()) else { return nil }
				let path = wholeRepository ? nil : Self.repositoryPath(of: file, root: root)
				guard wholeRepository || path != nil, case .success(let log) = git.log(path: path, limit: limit + 1, in: root) else { return nil }
				return (root, path, log)
			}.value
			self.git = git
			(root, path, commits) = found.map { ($0.0, $0.1, Array($0.2.prefix(limit))) } ?? (nil, nil, [])
			hasMore = (found?.2.count ?? 0) > limit
			if wholeRepository, let root { window.subtitle = root.lastPathComponent }
			table.reloadData()
			emptyLabel.isHidden = !commits.isEmpty
			table.enclosingScrollView?.isHidden = commits.isEmpty
			detail.enclosingScrollView?.isHidden = commits.isEmpty
			if !commits.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
			window.makeFirstResponder(table)
		}
	}

	/// Reads the log again with a higher limit. `--skip` is not reliable together with `--follow`.
	private func loadMore() {
		guard hasMore, !loadingMore, let git, let root else { return }
		loadingMore = true
		let path = path, limit = commits.count + pageSize
		Task {
			let log = await Task.detached(priority: .userInitiated) { try? git.log(path: path, limit: limit + 1, in: root).get() }.value
			loadingMore = false
			guard let log else { return hasMore = false }
			hasMore = log.count > limit
			show(Array(log.prefix(limit)))
		}
	}

	/// Replaces the list and keeps the selected commit.
	private func show(_ log: [GitCommit]) {
		if log.starts(with: commits) {
			let added = commits.count..<log.count
			commits = log
			table.insertRows(at: IndexSet(integersIn: added))
		} else { // the branch changed meanwhile
			let selected = commits.indices.contains(table.selectedRow) ? commits[table.selectedRow].hash : nil
			commits = log
			table.reloadData()
			if let row = commits.firstIndex(where: { $0.hash == selected }) { table.selectRowIndexes([row], byExtendingSelection: false) }
		}
	}

	override func showSelected() {
		guard commits.indices.contains(table.selectedRow), let root else {
			upload.isEnabled = false
			blame.isEnabled = false
			return clearDetail()
		}
		upload.isEnabled = true
		blame.isEnabled = true
		let hash = commits[table.selectedRow].hash, path = path
		showPatch { try? $0.showFile(hash, path: path, in: root).get() }
	}

	@objc func showBlame(_ sender: Any?) {
		guard commits.indices.contains(table.selectedRow), let git, let root, let path else { return }
		let hash = commits[table.selectedRow].hash
		Task {
			let name = await Task.detached(priority: .userInitiated) { git.path(of: path, in: hash, root: root) }.value
			guard window.isVisible else { return }
			blameWindow?.window.close()
			let blame = GitBlameWindow(file: file, version: GitFileVersion(hash: hash, path: name ?? path))
			blame.onClose = { [weak self] in self?.blameWindow = nil }
			blameWindow = blame
		}
	}

	override func windowWillClose(_ notification: Notification) {
		blameWindow?.window.close()
		super.windowWillClose(notification)
	}

	/// The files the commit changed, as they are now.
	@objc private func uploadCommit(_ sender: Any?) {
		guard commits.indices.contains(table.selectedRow), let git, let root, project?.isTrusted == true else { return }
		let hash = commits[table.selectedRow].hash
		Task {
			let paths = await Task.detached(priority: .userInitiated) { git.changedFiles(in: hash, root: root) }.value
			guard let project, let paths else { return }
			UploadFilesSheet.present(paths.map { .init(path: $0) }, in: root, project: project, over: window)
		}
	}

	// MARK: Table

	override var rowCount: Int { commits.count }

	// The selector is spelled out: Swift derives another one for a method the superclass does not have.
	@objc(tableView:didAddRowView:forRow:)
	func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
		if row == commits.count - 1 { loadMore() }
	}

	override func cell(row: Int) -> NSView? {
		let commit = commits[row]
		return Self.cell(commit.subject, "\(commit.author) · \(Self.dateFormat.string(from: commit.date)) · \(commit.shortHash)")
	}
}
