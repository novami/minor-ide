import AppKit
import MinorUI

/// Git › Stashes…: the stashes of the repository with the change of each, to apply, pop
/// or drop.
@MainActor
final class StashWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
	let window: NSWindow
	var onClose: (() -> Void)?
	/// Called before a stash is applied, false stops it (unsaved files).
	var prepare: (() -> Bool)?
	/// Called after the repository changed.
	var onChange: (() -> Void)?
	private let root: URL
	private var stashes: [GitStash] = []
	private let table = NSTableView()
	private let detail: NSTextView
	private let buttons = [NSButton(), NSButton(), NSButton()]
	private let emptyLabel = NSTextField(wrappingLabelWithString: Strings.stash.none)
	private var token = 0

	private static let dateFormat: DateFormatter = {
		let f = DateFormatter()
		f.dateStyle = .medium
		f.timeStyle = .short
		return f
	}()

	init(root: URL) {
		self.root = root
		window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 620),
		                  styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
		let scroll = NSTextView.scrollableTextView()
		detail = scroll.documentView as? NSTextView ?? NSTextView()
		super.init()
		window.title = Strings.stash.title
		window.isReleasedWhenClosed = false
		detail.isEditable = false
		detail.textContainerInset = NSSize(width: 6, height: 8)
		detail.setAccessibilityLabel(Strings.compare.comparison)
		table.addTableColumn(NSTableColumn(identifier: .init("stash")))
		table.headerView = nil
		table.style = .sourceList
		MinorMetrics.twoLineList.apply(to: table)
		table.dataSource = self
		table.delegate = self
		table.setAccessibilityLabel(Strings.stash.title)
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
		for (button, (title, action)) in zip(buttons, [(Strings.stash.apply, #selector(apply(_:))), (Strings.stash.pop, #selector(pop(_:))),
		                                               (Strings.stash.drop, #selector(drop(_:)))]) {
			button.title = title
			button.bezelStyle = .push
			button.target = self
			button.action = action
		}
		emptyLabel.textColor = .secondaryLabelColor
		emptyLabel.alignment = .center
		let bar = NSStackView(views: buttons)
		let content = NSView()
		for view in [split, bar, emptyLabel] as [NSView] {
			view.translatesAutoresizingMaskIntoConstraints = false
			content.addSubview(view)
		}
		NSLayoutConstraint.activate([
			split.topAnchor.constraint(equalTo: content.topAnchor),
			split.leadingAnchor.constraint(equalTo: content.leadingAnchor),
			split.trailingAnchor.constraint(equalTo: content.trailingAnchor),
			bar.topAnchor.constraint(equalTo: split.bottomAnchor, constant: 12),
			bar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
			bar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
			emptyLabel.centerXAnchor.constraint(equalTo: content.centerXAnchor),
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

	private func reload() {
		let root = root
		Task {
			guard let git = await ToolsModel.shared.gitTool() else { return }
			stashes = await Task.detached(priority: .userInitiated) { git.stashList(in: root) }.value
			table.reloadData()
			emptyLabel.isHidden = !stashes.isEmpty
			if !stashes.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
			showSelected()
		}
	}

	private var selected: GitStash? { stashes.indices.contains(table.selectedRow) ? stashes[table.selectedRow] : nil }

	private func showSelected() {
		buttons.forEach { $0.isEnabled = selected != nil }
		token += 1
		let current = token
		guard let ref = selected?.ref else { return detail.string = "" }
		let root = root
		Task {
			guard let git = await ToolsModel.shared.gitTool() else { return }
			let text = await Task.detached(priority: .userInitiated) { try? git.stashPatch(ref, in: root).get() }.value
			guard current == token else { return }
			detail.textStorage?.setAttributedString(GitHistoryWindow.colored(text.map { String(decoding: $0, as: UTF8.self) } ?? ""))
			detail.scrollToBeginningOfDocument(nil)
		}
	}

	private func run(_ action: GitTool.StashAction) {
		guard let ref = selected?.ref, prepare?() ?? true else { return }
		let root = root
		Task {
			guard let git = await ToolsModel.shared.gitTool() else { return }
			let result = await Task.detached(priority: .userInitiated) { git.stash(action, ref, in: root) }.value
			if case .failure(let failure) = result {
				let alert = NSAlert()
				alert.messageText = failure.message.isEmpty ? Strings.stash.failed : failure.message
				alert.runModal()
			}
			onChange?()
			reload()
		}
	}

	@objc private func apply(_ sender: Any?) { run(.apply) }
	@objc private func pop(_ sender: Any?) { run(.pop) }

	@objc private func drop(_ sender: Any?) {
		guard selected != nil else { return }
		let alert = NSAlert()
		alert.messageText = Strings.stash.dropQuestion
		alert.informativeText = Strings.stash.dropDetail
		alert.addButton(withTitle: Strings.stash.drop).hasDestructiveAction = true
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { [weak self] response in
			if response == .alertFirstButtonReturn { self?.run(.drop) }
		}
	}

	func windowWillClose(_ notification: Notification) { onClose?() }

	func numberOfRows(in tableView: NSTableView) -> Int { stashes.count }

	func tableViewSelectionDidChange(_ notification: Notification) { showSelected() }

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		let stash = stashes[row]
		let message = NSTextField(labelWithString: stash.message)
		message.font = MinorMetrics.twoLineList.font
		message.lineBreakMode = .byTruncatingTail
		let info = NSTextField(labelWithString: "\(stash.ref)  \(Self.dateFormat.string(from: stash.date))")
		info.font = MinorMetrics.detailFont
		info.textColor = .secondaryLabelColor
		let stack = NSStackView(views: [message, info])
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
		cell.textField = message
		return cell
	}
}
