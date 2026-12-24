import AppKit

/// Git › Pull Requests…: the open pull requests of the repository on GitHub, read with the user's `gh`.
/// The detail is the description with the changes.
@MainActor
final class PullRequestsWindow: ListDetailWindow {
	/// Called before another branch is checked out, false stops it (unsaved files).
	var prepare: (() -> Bool)?
	var onChange: (() -> Void)?
	private let root: URL
	private var requests: [PullRequest] = []
	private(set) var isLoading = false
	private lazy var checkOutButton = button(Strings.pullRequests.checkOut, #selector(checkOut(_:)))
	private lazy var openButton = button(Strings.pullRequests.openInBrowser, #selector(openInBrowser(_:)))

	init(root: URL) {
		self.root = root
		super.init(title: Strings.pullRequests.title, label: Strings.pullRequests.title, empty: Strings.pullRequests.loading, listWidth: 320)
		let new = button(Strings.pullRequests.new.withEllipsis, #selector(newRequest(_:)))
		layOut(bottom: NSStackView(views: [new, openButton, checkOutButton]), divider: 340)
		showSelected()
		reload()
		show()
	}

	private func tool() async -> Result<GitHubTool, GitHubTool.Failure> {
		guard let git = await ToolsModel.shared.gitTool(), let path = await ToolsModel.shared.processEnvironment().0.which("gh") else { return .failure(.notInstalled) }
		return .success(GitHubTool(path: path, git: git))
	}

	private func reload() {
		let root = root
		isLoading = true
		Task {
			let found: Result<[PullRequest], GitHubTool.Failure>
			switch await tool() {
			case .success(let tool): found = await Task.detached(priority: .userInitiated) { tool.pullRequests(in: root) }.value
			case .failure(let failure): found = .failure(failure)
			}
			isLoading = false
			requests = (try? found.get()) ?? []
			emptyLabel.stringValue = if case .failure(let failure) = found { Self.message(failure) } else { Strings.pullRequests.none }
			emptyLabel.isHidden = !requests.isEmpty
			table.reloadData()
			if !requests.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
			showSelected()
		}
	}

	private static func message(_ failure: GitHubTool.Failure) -> String {
		switch failure {
		case .notInstalled: Strings.pullRequests.notInstalled
		case .message(let said): said.isEmpty ? Strings.stash.failed : said
		}
	}

	private var selected: PullRequest? { requests.indices.contains(table.selectedRow) ? requests[table.selectedRow] : nil }

	override func showSelected() {
		checkOutButton.isEnabled = selected != nil
		openButton.isEnabled = selected?.url != nil
		guard let selected else { return clearDetail() }
		let root = root
		Task {
			guard case .success(let tool) = await tool(), self.selected == selected else { return }
			showPatch { _ in
				// Indented, so that a list in the text does not look like a change.
				let description = selected.body.split(separator: "\n", omittingEmptySubsequences: false).map { "  " + $0 }.joined(separator: "\n")
				let head = "  #\(selected.number)  \(selected.title)\n  \(selected.branch) → \(selected.base)\n" + (selected.body.isEmpty ? "" : "\n" + description + "\n")
				let changes = (try? tool.diff(selected.number, in: root).get()).map { String(decoding: $0, as: UTF8.self) } ?? ""
				return head + "\n" + changes
			}
		}
	}

	@objc private func openInBrowser(_ sender: Any?) { selected?.url.map { _ = NSWorkspace.shared.open($0) } }

	/// The page of GitHub for a pull request from the current branch.
	@objc private func newRequest(_ sender: Any?) {
		let root = root
		Task {
			guard let git = await ToolsModel.shared.gitTool() else { return }
			let page = await Task.detached(priority: .userInitiated) { () -> URL? in
				func text(_ arguments: [String]) -> String {
					git.run(arguments, in: root).flatMap { $0.status == 0 ? String(decoding: $0.stdout, as: UTF8.self) : nil }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
				}
				return GitHubTool.newPullRequest(remote: text(["remote", "get-url", "origin"]), branch: text(["branch", "--show-current"]))
			}.value
			guard let page else { return show(Strings.pullRequests.noGitHub) }
			NSWorkspace.shared.open(page)
		}
	}

	@objc private func checkOut(_ sender: Any?) {
		guard let selected else { return }
		let root = root
		checkOutButton.isEnabled = false
		Task {
			defer { checkOutButton.isEnabled = self.selected != nil }
			// The project stays trusted, and its tools run what the branch brings.
			if selected.isFromFork {
				guard await RemoteFiles.ask(Strings.pullRequests.forkQuestion(author: selected.author), detail: Strings.pullRequests.forkDetail,
				                            button: Strings.pullRequests.checkOut, over: window) else { return }
			}
			guard prepare?() ?? true, case .success(let tool) = await tool() else { return }
			let result = await Task.detached(priority: .userInitiated) { tool.checkOut(selected.number, in: root) }.value
			if case .failure(let failure) = result { show(Self.message(failure)) }
			onChange?()
		}
	}

	private func show(_ message: String) {
		let alert = NSAlert()
		alert.messageText = message
		alert.beginSheetModal(for: window)
	}

	override var rowCount: Int { requests.count }

	override func cell(row: Int) -> NSView? {
		let request = requests[row]
		let checks = switch request.checks {
		case .none: ""
		case .running: Strings.pullRequests.checksRunning
		case .passed: Strings.pullRequests.checksPassed
		case .failed: Strings.pullRequests.checksFailed
		}
		let info = ["#\(request.number)", request.isDraft ? Strings.pullRequests.draft : "", request.author, checks,
		            request.updated.map { Self.dateFormat.string(from: $0) } ?? ""].filter { !$0.isEmpty }.joined(separator: "  ·  ")
		return Self.cell(request.title, info)
	}
}
