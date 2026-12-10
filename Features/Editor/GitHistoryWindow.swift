import AppKit
import MinorUI

/// Git › History…: the commits that changed a file, newest first, with the change of the
/// selected one. Shown for the file open in the editor. Git › Repository History… lists all
/// the commits of the repository the file is in.
@MainActor
final class GitHistoryWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
	let window: NSWindow
	var onClose: (() -> Void)?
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
	private var token = 0
	private let table = NSTableView()
	private let detail: NSTextView
	private let emptyLabel = NSTextField(wrappingLabelWithString: Strings.git.noHistory)

	static let dateFormat: DateFormatter = {
		let f = DateFormatter()
		f.dateStyle = .medium
		f.timeStyle = .short
		return f
	}()

	init(file: URL, wholeRepository: Bool = false, pageSize: Int = 300) {
		self.pageSize = pageSize
		self.file = file
		self.wholeRepository = wholeRepository
		window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 620),
		                  styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
		let scroll = NSTextView.scrollableTextView()
		detail = scroll.documentView as? NSTextView ?? NSTextView()
		super.init()
		detail.isEditable = false
		detail.textContainerInset = NSSize(width: 6, height: 8)
		detail.setAccessibilityLabel(Strings.compare.comparison)

		table.addTableColumn(NSTableColumn(identifier: .init("commit")))
		table.headerView = nil
		table.style = .sourceList
		MinorMetrics.twoLineList.apply(to: table)
		table.dataSource = self
		table.delegate = self
		table.setAccessibilityLabel(Strings.git.history)
		let list = NSScrollView()
		list.documentView = table
		list.hasVerticalScroller = true
		list.autohidesScrollers = true
		list.drawsBackground = false

		let split = NSSplitView()
		split.isVertical = true
		split.dividerStyle = .thin
		split.addArrangedSubview(list)
		split.addArrangedSubview(scroll)
		split.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
		list.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
		emptyLabel.textColor = .secondaryLabelColor
		emptyLabel.alignment = .center
		emptyLabel.isHidden = true

		let content = NSView()
		for view in [split, emptyLabel] as [NSView] {
			view.translatesAutoresizingMaskIntoConstraints = false
			content.addSubview(view)
		}
		NSLayoutConstraint.activate([
			split.leadingAnchor.constraint(equalTo: content.leadingAnchor),
			split.trailingAnchor.constraint(equalTo: content.trailingAnchor),
			split.topAnchor.constraint(equalTo: content.topAnchor),
			split.bottomAnchor.constraint(equalTo: content.bottomAnchor),
			emptyLabel.centerXAnchor.constraint(equalTo: content.centerXAnchor),
			emptyLabel.centerYAnchor.constraint(equalTo: content.centerYAnchor),
			emptyLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
		])
		window.contentView = content
		split.setPosition(320, ofDividerAt: 0)
		if wholeRepository { emptyLabel.stringValue = Strings.git.noRepositoryHistory }
		window.title = wholeRepository ? Strings.git.repositoryHistory : file.lastPathComponent
		window.subtitle = wholeRepository ? "" : Strings.git.history
		window.isReleasedWhenClosed = false
		window.delegate = self
		window.center()
		window.makeKeyAndOrderFront(nil)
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

	private func showSelected() {
		token += 1
		let current = token
		guard commits.indices.contains(table.selectedRow), let git, let root else { return detail.string = "" }
		let hash = commits[table.selectedRow].hash
		let path = path
		Task {
			let text = await Task.detached(priority: .userInitiated) { try? git.show(hash, path: path, in: root).get() }.value
			guard current == token else { return }
			detail.textStorage?.setAttributedString(Self.colored(text ?? ""))
			detail.scrollToBeginningOfDocument(nil)
		}
	}

	/// A patch with added lines green, removed ones red and hunk headers dimmed.
	static func colored(_ patch: String) -> NSAttributedString {
		let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
		let text = NSMutableAttributedString()
		for line in patch.split(separator: "\n", omittingEmptySubsequences: false) {
			var color = NSColor.labelColor
			if line.hasPrefix("+"), !line.hasPrefix("+++") { color = .systemGreen }
			else if line.hasPrefix("-"), !line.hasPrefix("---") { color = .systemRed }
			else if line.hasPrefix("@@") || line.hasPrefix("diff ") { color = .secondaryLabelColor }
			text.append(NSAttributedString(string: line + "\n", attributes: [.font: font, .foregroundColor: color]))
		}
		return text
	}

	func windowWillClose(_ notification: Notification) { onClose?() }

	// MARK: Table

	func numberOfRows(in tableView: NSTableView) -> Int { commits.count }

	func tableViewSelectionDidChange(_ notification: Notification) { showSelected() }

	func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
		if row == commits.count - 1 { loadMore() }
	}

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		let commit = commits[row]
		let subject = NSTextField(labelWithString: commit.subject)
		subject.font = MinorMetrics.twoLineList.font
		subject.lineBreakMode = .byTruncatingTail
		let info = NSTextField(labelWithString: "\(commit.author) · \(Self.dateFormat.string(from: commit.date)) · \(commit.shortHash)")
		info.font = MinorMetrics.detailFont
		info.textColor = .secondaryLabelColor
		info.lineBreakMode = .byTruncatingTail
		let stack = NSStackView(views: [subject, info])
		stack.orientation = .vertical
		stack.alignment = .leading
		stack.spacing = 1
		let cell = NSTableCellView()
		stack.translatesAutoresizingMaskIntoConstraints = false
		cell.addSubview(stack)
		NSLayoutConstraint.activate([
			stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
			stack.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -6),
			stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
		])
		cell.textField = subject
		return cell
	}
}
