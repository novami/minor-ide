import AppKit
import MinorUI

/// Git › Remotes…: the remotes of the repository with their addresses, to add or remove one.
@MainActor
final class RemotesWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
	let window: NSWindow
	var onClose: (() -> Void)?
	/// Asked before a command: a sheet may outlive the project's trust.
	var isAllowed: () -> Bool = { false }
	/// Called after the repository changed.
	var onChange: (() -> Void)?
	private let root: URL
	private var remotes: [GitRemote] = []
	private let table = NSTableView()
	private let addButton = NSButton(title: Strings.common.add.withEllipsis, target: nil, action: nil)
	private let removeButton = NSButton(title: Strings.remotes.remove, target: nil, action: nil)
	private let emptyLabel = NSTextField(wrappingLabelWithString: Strings.remotes.none)
	/// The fields of the open Add sheet.
	private var form: (name: NSTextField, address: NSTextField, problem: NSTextField, confirm: NSButton)?

	init(root: URL) {
		self.root = root
		window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 320),
		                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
		super.init()
		window.title = Strings.remotes.title
		window.isReleasedWhenClosed = false
		window.contentMinSize = NSSize(width: 420, height: 220)
		table.addTableColumn(NSTableColumn(identifier: .init("remote")))
		table.headerView = nil
		MinorMetrics.twoLineList.apply(to: table)
		table.dataSource = self
		table.delegate = self
		table.setAccessibilityLabel(Strings.remotes.title)
		let list = NSScrollView()
		list.documentView = table
		list.hasVerticalScroller = true
		list.autohidesScrollers = true
		list.borderType = .bezelBorder
		for (button, action) in [(addButton, #selector(add(_:))), (removeButton, #selector(remove(_:)))] {
			button.target = self
			button.action = action
		}
		emptyLabel.textColor = .secondaryLabelColor
		emptyLabel.alignment = .center
		let bar = NSStackView(views: [removeButton, addButton])
		let content = NSView()
		for view in [list, bar, emptyLabel] as [NSView] {
			view.translatesAutoresizingMaskIntoConstraints = false
			content.addSubview(view)
		}
		NSLayoutConstraint.activate([
			list.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
			list.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
			list.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
			bar.topAnchor.constraint(equalTo: list.bottomAnchor, constant: 12),
			bar.trailingAnchor.constraint(equalTo: list.trailingAnchor),
			bar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
			emptyLabel.centerXAnchor.constraint(equalTo: list.centerXAnchor),
			emptyLabel.centerYAnchor.constraint(equalTo: list.centerYAnchor),
			emptyLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 360)
		])
		window.contentView = content
		window.delegate = self
		window.center()
		emptyLabel.isHidden = true
		removeButton.isEnabled = false
		reload()
		window.makeKeyAndOrderFront(nil)
		window.makeFirstResponder(table)
	}

	private func reload() {
		let root = root
		Task {
			guard let git = await ToolsModel.shared.gitTool() else { return }
			remotes = await Task.detached(priority: .userInitiated) { git.remoteList(in: root) }.value
			table.reloadData()
			emptyLabel.isHidden = !remotes.isEmpty
			removeButton.isEnabled = table.selectedRow >= 0
		}
	}

	private func run(_ command: @escaping @Sendable (GitTool, URL) -> Result<Data, GitFailure>) {
		let root = root
		Task {
			guard let git = await ToolsModel.shared.gitTool(), isAllowed() else { return }
			let result = await Task.detached(priority: .userInitiated) { command(git, root) }.value
			if case .failure(let failure) = result {
				let alert = NSAlert()
				alert.messageText = failure.message.isEmpty ? Strings.git.failed : failure.message
				alert.beginSheetModal(for: window) { _ in }
			}
			onChange?()
			reload()
		}
	}

	@objc private func add(_ sender: Any?) {
		let name = NSTextField(string: remotes.isEmpty ? "origin" : "")
		name.placeholderString = Strings.common.name
		name.setAccessibilityLabel(Strings.common.name)
		let address = NSTextField(string: "")
		address.placeholderString = Strings.remotes.address
		address.setAccessibilityLabel(Strings.remotes.address)
		let problem = NSTextField(wrappingLabelWithString: "")
		problem.textColor = .secondaryLabelColor
		problem.font = MinorMetrics.detailFont
		let stack = NSStackView(views: [name, address, problem])
		stack.orientation = .vertical
		stack.alignment = .leading
		for field in [name, address, problem] { field.widthAnchor.constraint(equalToConstant: 340).isActive = true }
		problem.heightAnchor.constraint(equalToConstant: 32).isActive = true
		stack.frame.size = stack.fittingSize
		name.delegate = self
		address.delegate = self
		let alert = NSAlert()
		alert.messageText = Strings.remotes.addRemote
		alert.accessoryView = stack
		let confirm = alert.addButton(withTitle: Strings.common.add)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = remotes.isEmpty ? address : name
		form = (name, address, problem, confirm)
		validate()
		alert.beginSheetModal(for: window) { [weak self] response in
			guard let self else { return }
			form = nil
			let title = GitBranchName.sanitized(name.stringValue)
			let url = address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
			guard response == .alertFirstButtonReturn, !title.isEmpty, GitAddress.isValid(url) else { return }
			run { $0.addRemote(title, address: url, in: $1) }
		}
	}

	func controlTextDidChange(_ note: Notification) {
		if let field = note.object as? NSTextField, field === form?.name {
			let name = GitBranchName.sanitized(field.stringValue, final: false)
			if name != field.stringValue { field.stringValue = name }
		}
		validate()
	}

	private func validate() {
		guard let form else { return }
		let address = form.address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
		let name = GitBranchName.sanitized(form.name.stringValue)
		let taken = remotes.contains { $0.name == name }
		let problem = GitAddress.problem(address)
		form.problem.stringValue = if taken {
			Strings.common.alreadyExists(name: name)
		} else if address.isEmpty {
			""
		} else {
			switch problem {
			case .unencrypted: Strings.clone.unencryptedAddress
			case .secret: Strings.clone.passwordInAddress
			case .unsupported, nil: ""
			}
		}
		form.confirm.isEnabled = !name.isEmpty && !taken && problem == nil
	}

	@objc private func remove(_ sender: Any?) {
		guard remotes.indices.contains(table.selectedRow) else { return }
		let name = remotes[table.selectedRow].name
		let alert = NSAlert()
		alert.messageText = Strings.remotes.removeQuestion(name: name)
		alert.informativeText = Strings.remotes.removeDetail
		alert.addButton(withTitle: Strings.remotes.remove).hasDestructiveAction = true
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { [weak self] response in
			if response == .alertFirstButtonReturn { self?.run { $0.removeRemote(name, in: $1) } }
		}
	}

	func windowWillClose(_ notification: Notification) { onClose?() }

	func numberOfRows(in tableView: NSTableView) -> Int { remotes.count }

	func tableViewSelectionDidChange(_ notification: Notification) { removeButton.isEnabled = table.selectedRow >= 0 }

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		let remote = remotes[row]
		let name = NSTextField(labelWithString: remote.name)
		name.font = MinorMetrics.twoLineList.font
		let address = NSTextField(labelWithString: GitAddress.withoutSecret(remote.address))
		address.font = MinorMetrics.detailFont
		address.textColor = .secondaryLabelColor
		address.lineBreakMode = .byTruncatingMiddle
		address.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		let stack = NSStackView(views: [name, address])
		stack.orientation = .vertical
		stack.alignment = .leading
		stack.spacing = 1
		stack.translatesAutoresizingMaskIntoConstraints = false
		let cell = NSTableCellView()
		cell.addSubview(stack)
		NSLayoutConstraint.activate([
			stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
			stack.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -6),
			stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
		])
		cell.textField = name
		return cell
	}
}
