import AppKit
import MinorUI

/// Git › Cherry-Pick…: the commits of another branch that this one does not have, to take
/// over one by one.
@MainActor
final class CherryPickWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
	let window: NSWindow
	var onClose: (() -> Void)?
	/// Called with the hashes of the chosen commits, oldest first.
	var onPick: (([String]) -> Void)?
	private let root: URL
	private let current: String
	private var commits: [GitCommit] = []
	private let branchPopup = NSPopUpButton(frame: .zero, pullsDown: false)
	private let table = NSTableView()
	private let detail: NSTextView
	private let pickButton = NSButton()
	private let emptyLabel = NSTextField(wrappingLabelWithString: Strings.cherryPick.none)
	private var token = 0

	private static let dateFormat: DateFormatter = {
		let f = DateFormatter()
		f.dateStyle = .medium
		f.timeStyle = .short
		return f
	}()

	init(root: URL, current: String, branches: [String]) {
		self.root = root
		self.current = current
		window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 620),
		                  styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
		let scroll = NSTextView.scrollableTextView()
		detail = scroll.documentView as? NSTextView ?? NSTextView()
		super.init()
		window.title = Strings.cherryPick.title
		window.subtitle = current
		window.isReleasedWhenClosed = false
		detail.isEditable = false
		detail.textContainerInset = NSSize(width: 6, height: 8)
		detail.setAccessibilityLabel(Strings.compare.comparison)
		branchPopup.addItems(withTitles: branches)
		branchPopup.target = self
		branchPopup.action = #selector(branchChanged(_:))
		branchPopup.setAccessibilityLabel(Strings.cherryPick.fromBranch)
		let branchLabel = NSTextField(labelWithString: Strings.cherryPick.fromBranch)
		table.addTableColumn(NSTableColumn(identifier: .init("commit")))
		table.headerView = nil
		table.style = .sourceList
		MinorMetrics.twoLineList.apply(to: table)
		table.allowsMultipleSelection = true
		table.dataSource = self
		table.delegate = self
		table.setAccessibilityLabel(Strings.cherryPick.title)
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
		list.widthAnchor.constraint(greaterThanOrEqualToConstant: 280).isActive = true
		pickButton.title = Strings.cherryPick.pick
		pickButton.bezelStyle = .push
		pickButton.target = self
		pickButton.action = #selector(pick(_:))
		emptyLabel.textColor = .secondaryLabelColor
		emptyLabel.alignment = .center
		let top = NSStackView(views: [branchLabel, branchPopup])
		let content = NSView()
		for view in [top, split, pickButton, emptyLabel] as [NSView] {
			view.translatesAutoresizingMaskIntoConstraints = false
			content.addSubview(view)
		}
		NSLayoutConstraint.activate([
			top.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
			top.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
			split.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 10),
			split.leadingAnchor.constraint(equalTo: content.leadingAnchor),
			split.trailingAnchor.constraint(equalTo: content.trailingAnchor),
			pickButton.topAnchor.constraint(equalTo: split.bottomAnchor, constant: 12),
			pickButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
			pickButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
			emptyLabel.centerXAnchor.constraint(equalTo: split.centerXAnchor),
			emptyLabel.centerYAnchor.constraint(equalTo: split.centerYAnchor),
			emptyLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 420)
		])
		window.contentView = content
		window.delegate = self
		window.center()
		reload()
		window.makeKeyAndOrderFront(nil)
		window.makeFirstResponder(table)
	}

	@objc private func branchChanged(_ sender: Any?) { reload() }

	private func reload() {
		guard let branch = branchPopup.titleOfSelectedItem else { return }
		let root = root
		Task {
			guard let git = await ToolsModel.shared.gitTool() else { return }
			let found = await Task.detached(priority: .userInitiated) { try? git.missingCommits(from: branch, in: root).get() }.value
			guard branch == branchPopup.titleOfSelectedItem else { return }
			commits = found ?? []
			table.reloadData()
			emptyLabel.isHidden = !commits.isEmpty
			if !commits.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
			showSelected()
		}
	}

	private func showSelected() {
		pickButton.isEnabled = !table.selectedRowIndexes.isEmpty
		token += 1
		let current = token
		guard commits.indices.contains(table.selectedRow) else { return detail.string = "" }
		let hash = commits[table.selectedRow].hash, root = root
		Task {
			guard let git = await ToolsModel.shared.gitTool() else { return }
			let text = await Task.detached(priority: .userInitiated) { try? git.show(hash, in: root).get() }.value
			guard current == token else { return }
			detail.textStorage?.setAttributedString(GitHistoryWindow.colored(text ?? ""))
			detail.scrollToBeginningOfDocument(nil)
		}
	}

	@objc private func pick(_ sender: Any?) {
		// The list is newest first, a cherry-pick has to go in the order they were made.
		let hashes = table.selectedRowIndexes.sorted(by: >).map { commits[$0].hash }
		guard !hashes.isEmpty else { return }
		let alert = NSAlert()
		alert.messageText = Strings.cherryPick.question(branch: current)
		alert.informativeText = Strings.cherryPick.detail
		alert.addButton(withTitle: Strings.cherryPick.pick)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { [weak self] response in
			guard response == .alertFirstButtonReturn, let self else { return }
			onPick?(hashes)
			window.close()
		}
	}

	func windowWillClose(_ notification: Notification) { onClose?() }

	func numberOfRows(in tableView: NSTableView) -> Int { commits.count }

	func tableViewSelectionDidChange(_ notification: Notification) { showSelected() }

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		let commit = commits[row]
		let subject = NSTextField(labelWithString: commit.subject)
		subject.font = MinorMetrics.twoLineList.font
		subject.lineBreakMode = .byTruncatingTail
		let info = NSTextField(labelWithString: "\(commit.shortHash)  \(commit.author)  \(Self.dateFormat.string(from: commit.date))")
		info.font = MinorMetrics.detailFont
		info.textColor = .secondaryLabelColor
		let stack = NSStackView(views: [subject, info])
		stack.orientation = .vertical
		stack.alignment = .leading
		stack.spacing = 1
		stack.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
		let cell = NSTableCellView()
		stack.translatesAutoresizingMaskIntoConstraints = false
		cell.addSubview(stack)
		NSLayoutConstraint.activate([
			stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
			stack.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor),
			stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
		])
		cell.textField = subject
		return cell
	}
}
