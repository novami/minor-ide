import AppKit
import MinorUI

/// Git › Remotes…: the remotes of the repository with their addresses, to add, edit or remove one.
/// A new address is saved only when its server answers.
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
	private let addButton = NSButton(image: NSImage.symbol("plus", Strings.common.add), target: nil, action: nil)
	private let removeButton = NSButton(image: NSImage.symbol("minus", Strings.remotes.remove), target: nil, action: nil)
	private let editButton = NSButton(title: Strings.remotes.edit, target: nil, action: nil)
	private let emptyLabel = NSTextField(wrappingLabelWithString: Strings.remotes.none)
	/// The fields of the open Add or Edit sheet.
	private var form: (name: NSTextField, address: NSTextField, problem: NSTextField, confirm: NSButton, editing: GitRemote?, sheet: NSWindow)?
	/// The running connection check of the sheet.
	private var check: CancelToken?
	/// Icons of the servers asked since the window opened, nil for one without a usable icon.
	private var icons: [URL: NSImage?] = [:]

	init(root: URL) {
		self.root = root
		window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 180),
		                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
		super.init()
		window.title = Strings.remotes.title
		window.isReleasedWhenClosed = false
		window.contentMinSize = NSSize(width: 340, height: 160)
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
		table.target = self
		table.doubleAction = #selector(rowOpened(_:))
		addButton.toolTip = Strings.common.add
		removeButton.toolTip = Strings.remotes.remove
		editButton.image = NSImage.symbol("pencil", nil)
		editButton.imagePosition = .imageLeading
		for (button, action) in [(addButton, #selector(add(_:))), (removeButton, #selector(remove(_:))),
		                         (editButton, #selector(edit(_:)))] {
			button.target = self
			button.action = action
		}
		emptyLabel.textColor = .secondaryLabelColor
		emptyLabel.alignment = .center
		let bar = NSStackView(views: [addButton, removeButton, editButton])
		let content = NSView()
		for view in [list, bar, emptyLabel] as [NSView] {
			view.translatesAutoresizingMaskIntoConstraints = false
			content.addSubview(view)
		}
		NSLayoutConstraint.activate([
			list.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
			list.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
			list.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
			bar.topAnchor.constraint(equalTo: list.bottomAnchor, constant: 8),
			bar.leadingAnchor.constraint(equalTo: list.leadingAnchor),
			bar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
			emptyLabel.centerXAnchor.constraint(equalTo: list.centerXAnchor),
			emptyLabel.centerYAnchor.constraint(equalTo: list.centerYAnchor),
			emptyLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320)
		])
		window.contentView = content
		window.delegate = self
		window.center()
		emptyLabel.isHidden = true
		updateButtons()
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
			updateButtons()
			loadIcons()
		}
	}

	private func loadIcons() {
		for url in Set(remotes.compactMap { Favicon.url(for: $0.address) }) where icons[url] == nil {
			icons.updateValue(nil, forKey: url)
			Task { [weak self] in
				guard let image = await Favicon.load(url), let self else { return }
				icons[url] = NSImage(cgImage: image, size: NSSize(width: 16, height: 16))
				table.reloadData()
			}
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

	@objc private func add(_ sender: Any?) { ask(nil) }

	@objc private func edit(_ sender: Any?) {
		if remotes.indices.contains(table.selectedRow) { ask(remotes[table.selectedRow]) }
	}

	@objc private func rowOpened(_ sender: Any?) {
		if remotes.indices.contains(table.clickedRow) { ask(remotes[table.clickedRow]) }
	}

	/// The sheet of a new remote, or of the one being edited.
	private func ask(_ remote: GitRemote?) {
		let shown = remote.map { GitAddress.withoutSecret($0.address) } ?? ""
		let name = NSTextField(string: remote?.name ?? (remotes.isEmpty ? "origin" : ""))
		name.placeholderString = Strings.common.name
		name.setAccessibilityLabel(Strings.common.name)
		let address = NSTextField(string: shown)
		address.placeholderString = Strings.remotes.address
		address.setAccessibilityLabel(Strings.remotes.address)
		let problem = NSTextField(wrappingLabelWithString: "")
		problem.textColor = .secondaryLabelColor
		problem.font = MinorMetrics.detailFont
		let stack = NSStackView(views: [name, address, problem])
		stack.orientation = .vertical
		stack.alignment = .leading
		for field in [name, address, problem] { field.widthAnchor.constraint(equalToConstant: 340).isActive = true }
		problem.heightAnchor.constraint(equalToConstant: 48).isActive = true
		stack.frame.size = stack.fittingSize
		name.delegate = self
		address.delegate = self
		let alert = NSAlert()
		alert.messageText = remote == nil ? Strings.remotes.addRemote : Strings.remotes.editRemote
		alert.accessoryView = stack
		let confirm = alert.addButton(withTitle: remote == nil ? Strings.common.add : Strings.common.save)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = remote != nil || remotes.isEmpty ? address : name
		form = (name, address, problem, confirm, remote, alert.window)
		// The button does not close the sheet by itself, the server is asked first.
		confirm.target = self
		confirm.action = #selector(confirmSheet(_:))
		confirm.keyEquivalent = "\r"
		validate()
		alert.beginSheetModal(for: window) { [weak self] response in
			guard let self else { return }
			form = nil
			check?.cancel()
			check = nil
			let typed = name.stringValue
			// An existing name is kept as it is, even one the sheet would not allow for a new remote.
			let title = typed == remote?.name ? typed : GitBranchName.sanitized(typed)
			let url = address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
			// An unchanged address is not written back: it may be shortened for display.
			let changed = url != shown
			guard response == .alertFirstButtonReturn, !title.isEmpty, !changed || GitAddress.isValid(url) else { return }
			guard let remote else { return run { $0.addRemote(title, address: url, in: $1) } }
			guard changed || title != remote.name else { return }
			run { git, root in
				var result: Result<Data, GitFailure> = .success(Data())
				if title != remote.name { result = git.renameRemote(remote.name, to: title, in: root) }
				if changed, case .success = result { result = git.setRemoteAddress(url, of: title, in: root) }
				return result
			}
		}
	}

	/// Ends the sheet once the server of a new or changed address answered.
	@objc private func confirmSheet(_ sender: Any?) {
		guard let form, check == nil else { return }
		let url = form.address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
		let unchanged = form.editing.map { url == GitAddress.withoutSecret($0.address) } ?? false
		guard !unchanged else { return window.endSheet(form.sheet, returnCode: .alertFirstButtonReturn) }
		guard GitAddress.isValid(url) else { return }
		let token = CancelToken()
		check = token
		setChecking(true)
		form.problem.stringValue = Strings.remotes.checking
		form.problem.toolTip = nil
		let root = root
		Task {
			let git = await ToolsModel.shared.gitTool()
			guard check === token else { return }
			var result: Result<Data, GitFailure> = .failure(GitFailure(message: ""))
			if let git, isAllowed() {
				let reach: @Sendable () -> Result<Data, GitFailure> = { git.reachRemote(url, in: root, cancel: token) }
				result = await Task.detached(priority: .userInitiated, operation: reach).value
				// An SSH server not known yet: ask about its key and try once more.
				if case .failure(let failure) = result, failure.message.contains("Host key verification failed"),
				   let login = SSHLogin(gitAddress: url), check === token,
				   await trustHost(login, environment: git.environment, cancel: token), isAllowed() {
					result = await Task.detached(priority: .userInitiated, operation: reach).value
				}
			}
			// Cancelled, or another sheet is open by now.
			guard check === token else { return }
			check = nil
			setChecking(false)
			switch result {
			case .success:
				window.endSheet(form.sheet, returnCode: .alertFirstButtonReturn)
			case .failure(let failure):
				let line = failure.message.split(whereSeparator: \.isNewline)
					// A changed key is reported in a frame of "@".
					.first { !$0.hasPrefix("@") }.map(String.init)
				form.problem.stringValue = line.map { Strings.remotes.unreachable(message: $0) } ?? Strings.remotes.noAnswer
				form.problem.toolTip = failure.message
			}
		}
	}

	private func trustHost(_ login: SSHLogin, environment: [String: String], cancel: CancelToken) async -> Bool {
		let sheet = form?.sheet
		let trusted = try? await SSHForward.trustHost(login, environment: environment, cancel: cancel) { prompt in
			await SSHPromptAlert.ask(prompt, connection: login.host, over: sheet) != nil
		}
		return trusted ?? false
	}

	private func setChecking(_ checking: Bool) {
		form?.name.isEnabled = !checking
		form?.address.isEnabled = !checking
		form?.confirm.isEnabled = !checking
	}

	func controlTextDidChange(_ note: Notification) {
		if let field = note.object as? NSTextField, field === form?.name {
			let name = GitBranchName.sanitized(field.stringValue, final: false)
			if name != field.stringValue, field.stringValue != form?.editing?.name { field.stringValue = name }
		}
		validate()
	}

	private func validate() {
		guard let form else { return }
		let address = form.address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
		let typed = form.name.stringValue
		let kept = typed == form.editing?.name
		let name = kept ? typed : GitBranchName.sanitized(typed)
		let taken = !kept && remotes.contains { $0.name == name }
		let unchanged = form.editing.map { address == GitAddress.withoutSecret($0.address) } ?? false
		let problem = unchanged ? nil : GitAddress.problem(address)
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

	func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }

	/// Remove and Edit, and the pencil of the selected row, follow the selection.
	private func updateButtons() {
		let selected = table.selectedRow
		removeButton.isEnabled = selected >= 0
		editButton.isEnabled = selected >= 0
		table.enumerateAvailableRowViews { view, row in
			(view.view(atColumn: 0) as? RemoteCell)?.pencil.isHidden = row != selected
		}
	}

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		let remote = remotes[row]
		let cell = RemoteCell(name: remote.name, address: GitAddress.withoutSecret(remote.address),
		                      favicon: Favicon.url(for: remote.address).flatMap { icons[$0] }.flatMap { $0 })
		cell.pencil.target = self
		cell.pencil.action = #selector(edit(_:))
		cell.pencil.isHidden = row != tableView.selectedRow
		return cell
	}
}

/// A remote's name above its address, between an icon and the pencil of the selected row.
private final class RemoteCell: NSTableCellView {
	let pencil = NSButton(image: NSImage.symbol("pencil", Strings.remotes.editRemote), target: nil, action: nil)

	init(name: String, address: String, favicon: NSImage?) {
		super.init(frame: .zero)
		let icon = NSImageView(image: favicon ?? NSImage.symbol("network", nil))
		if favicon != nil {
			// Many favicons are dark on a transparent ground.
			icon.wantsLayer = true
			icon.layer?.backgroundColor = NSColor.white.cgColor
			icon.layer?.cornerRadius = 4
		}
		let title = NSTextField(labelWithString: name)
		title.font = MinorMetrics.twoLineList.font
		let detail = NSTextField(labelWithString: address)
		detail.font = MinorMetrics.detailFont
		detail.textColor = .secondaryLabelColor
		detail.lineBreakMode = .byTruncatingMiddle
		detail.toolTip = address
		detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		let stack = NSStackView(views: [title, detail])
		stack.orientation = .vertical
		stack.alignment = .leading
		stack.spacing = 1
		pencil.isBordered = false
		pencil.toolTip = Strings.remotes.editRemote
		for view in [icon, stack, pencil] as [NSView] {
			view.translatesAutoresizingMaskIntoConstraints = false
			addSubview(view)
		}
		NSLayoutConstraint.activate([
			icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
			icon.widthAnchor.constraint(equalToConstant: 18),
			icon.heightAnchor.constraint(equalToConstant: 18),
			icon.centerYAnchor.constraint(equalTo: centerYAnchor),
			stack.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
			stack.trailingAnchor.constraint(lessThanOrEqualTo: pencil.leadingAnchor, constant: -6),
			stack.centerYAnchor.constraint(equalTo: centerYAnchor),
			pencil.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
			pencil.widthAnchor.constraint(equalToConstant: 18),
			pencil.centerYAnchor.constraint(equalTo: centerYAnchor)
		])
		textField = title
		imageView = icon
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }
}
