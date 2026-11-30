import AppKit

/// Docker: a section of the bottom panel with the services of the project's Compose
/// application. Commands run in tabs of the terminal; the list follows Docker's events while
/// it is on screen. Nothing runs in Restricted Mode.
@MainActor
final class DockerPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
	/// How soon the watch of Docker's events may start again.
	private static let watchPause: TimeInterval = 5

	let view = PanelContentView()
	private let project: Project
	private let status = NSTextField(labelWithString: "")
	private let table = ActionTable()
	private let upButton = NSButton(title: "Up", target: nil, action: nil)
	private let stopButton = NSButton(title: "Stop", target: nil, action: nil)
	private let restartButton = NSButton(title: "Restart", target: nil, action: nil)
	private let downButton = NSButton(title: "Down", target: nil, action: nil)
	private let buildButton = NSButton(title: "Build", target: nil, action: nil)
	private let logsButton = NSButton(title: Strings.docker.logs, target: nil, action: nil)
	private let shellButton = NSButton(title: "Shell", target: nil, action: nil)
	private let refreshButton = NSButton(title: Strings.docker.refresh, target: nil, action: nil)

	private enum State: Equatable {
		case restricted, loading, notInstalled, noComposeFile, ready
		case stopped(String)
		case failed(String)
	}

	private var state = State.loading
	private var services: [Compose.Service] = []
	private var docker: DockerTool?
	private var refreshing = false
	private var refreshAgain = false
	private var refreshPending = false
	/// A check of what Up would allow is running.
	private var checking = false
	private var watch: CancelToken?
	private var watchStarted = Date.distantPast

	init(project: Project) {
		self.project = project
		super.init()
		build()
		view.onShow = { [weak self] in self?.refresh() }
		view.onHide = { [weak self] in self?.stop() }
		project.onTrustChange.append { [weak self] in
			self?.stop()
			self?.refresh()
		}
		update()
	}

	private func build() {
		status.textColor = .secondaryLabelColor
		status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		status.lineBreakMode = .byTruncatingTail
		status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		table.addTableColumn(NSTableColumn(identifier: .init("service")))
		table.headerView = nil
		table.style = .plain
		table.rowSizeStyle = .small
		table.rowHeight = 20
		table.allowsMultipleSelection = true
		table.dataSource = self
		table.delegate = self
		table.target = self
		table.doubleAction = #selector(logs(_:))
		table.onReturn = { [weak self] in self?.logs(nil) }
		table.setAccessibilityLabel(Strings.docker.services)
		let menu = NSMenu()
		menu.delegate = self
		table.menu = menu
		let list = NSScrollView()
		list.documentView = table
		list.hasVerticalScroller = true
		list.autohidesScrollers = true
		list.drawsBackground = false

		let buttons = [upButton, stopButton, restartButton, downButton, buildButton, logsButton, shellButton, refreshButton]
		let actions = [#selector(up(_:)), #selector(stopServices(_:)), #selector(restart(_:)), #selector(down(_:)),
		               #selector(buildServices(_:)), #selector(logs(_:)), #selector(shell(_:)), #selector(refreshClicked(_:))]
		for (button, action) in zip(buttons, actions) {
			button.target = self
			button.action = action
			button.controlSize = .small
		}
		let header = NSStackView(views: buttons)
		header.spacing = 6

		for v in [header, status, list] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			view.addSubview(v)
		}
		NSLayoutConstraint.activate([
			header.topAnchor.constraint(equalTo: view.topAnchor, constant: 6),
			header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
			header.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -8),
			status.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 6),
			status.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
			status.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -8),
			list.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 6),
			list.leadingAnchor.constraint(equalTo: view.leadingAnchor),
			list.trailingAnchor.constraint(equalTo: view.trailingAnchor),
			list.bottomAnchor.constraint(equalTo: view.bottomAnchor),
		])
	}

	/// Puts the keyboard focus on the list.
	func focus() { view.window?.makeFirstResponder(table) }

	/// Ends the watch (the panel is hidden or the project closes).
	func stop() {
		watch?.cancel()
		watch = nil
		watchStarted = .distantPast
	}

	// MARK: Status

	/// Reads the services again, only while the panel is on screen.
	func refresh() {
		guard project.isTrusted else {
			services = []
			state = .restricted
			return show()
		}
		guard view.window != nil else { return }
		guard !refreshing else { return refreshAgain = true }
		refreshing = true
		Task {
			let (login, environment) = await project.toolEnvironment()
			let tool = login.which("docker").map { DockerTool(path: $0, environment: environment) }
			let root = project.url
			let result = await Task.detached(priority: .userInitiated) { () -> (State, [Compose.Service]) in
				guard let tool else { return (.notInstalled, []) }
				if case .failure(let failure) = tool.engineVersion() { return (.stopped(failure.message), []) }
				guard Compose.isConfigured(root) else { return (.noComposeFile, []) }
				switch tool.composeServices(root) {
				case .success(let services): return (.ready, services)
				case .failure(let failure): return (.failed(failure.message), [])
				}
			}.value
			refreshing = false
			if project.isTrusted {
				docker = tool
				let selected = Set(selectedServices.map(\.name))
				(state, services) = result
				show()
				table.selectRowIndexes(IndexSet(services.indices.filter { selected.contains(services[$0].name) }),
				                       byExtendingSelection: false)
				startWatch()
			}
			if refreshAgain {
				refreshAgain = false
				refresh()
			}
		}
	}

	/// Once per burst of events.
	private func changed() {
		guard !refreshPending else { return }
		refreshPending = true
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
			self?.refreshPending = false
			self?.refresh()
		}
	}

	/// Follows the engine while the panel is on screen and the engine answers.
	private func startWatch() {
		let engineRuns = switch state {
		case .ready, .noComposeFile, .failed: true
		default: false
		}
		guard engineRuns, view.window != nil, watch == nil, let docker,
		      Date().timeIntervalSince(watchStarted) > Self.watchPause else { return }
		let token = CancelToken()
		watch = token
		watchStarted = Date()
		let changed: @Sendable () -> Void = { [weak self] in
			Task { @MainActor in self?.changed() }
		}
		let ended: @Sendable () -> Void = { [weak self] in
			Task { @MainActor in
				// Ended by itself: the engine may have stopped.
				guard let self, self.watch === token else { return }
				self.watch = nil
				self.changed()
			}
		}
		Thread.detachNewThread {
			docker.watchContainers(cancel: token, onChange: changed)
			ended()
		}
	}

	private func show() {
		table.reloadData()
		update()
	}

	private func update() {
		let old = status.stringValue
		status.toolTip = nil
		switch state {
		case .restricted: status.stringValue = Strings.docker.restricted
		case .loading: status.stringValue = Strings.docker.loading
		case .notInstalled: status.stringValue = Strings.docker.notInstalled
		case .noComposeFile: status.stringValue = Strings.docker.noComposeFile
		case .stopped(let message):
			status.stringValue = Strings.docker.notRunning
			status.toolTip = message
		case .failed(let message):
			status.stringValue = message.split(separator: "\n").last.map(String.init) ?? Strings.docker.failed
			status.toolTip = message
		case .ready:
			let running = services.count { $0.isRunning }
			status.stringValue = Strings.docker.runningCount(count: services.count, running: running)
		}
		if status.stringValue != old { NSAccessibility.post(element: status, notification: .valueChanged) }
		let ready = state == .ready
		let targets = selectedServices.isEmpty ? services : selectedServices
		let anyRunning = ready && targets.contains { $0.isRunning }
		upButton.isEnabled = ready && !checking
		buildButton.isEnabled = ready
		stopButton.isEnabled = anyRunning
		restartButton.isEnabled = ready && targets.contains { $0.state != nil }
		downButton.isEnabled = ready && services.contains { $0.state != nil }
		logsButton.isEnabled = ready && targets.contains { $0.state != nil }
		shellButton.isEnabled = shellService != nil
		refreshButton.isEnabled = state != .restricted
	}

	// MARK: Commands

	private var selectedServices: [Compose.Service] {
		table.selectedRowIndexes.filter { services.indices.contains($0) }.map { services[$0] }
	}

	/// The one running service a shell opens in.
	private var shellService: Compose.Service? {
		guard state == .ready else { return nil }
		let candidates = selectedServices.isEmpty ? services : selectedServices
		return candidates.count == 1 && candidates[0].isRunning ? candidates[0] : nil
	}

	/// Runs `docker compose …` in a terminal tab named after the command.
	private func compose(_ arguments: [String], services names: [String]) {
		guard project.isTrusted, let docker,
		      let terminal = (view.window?.delegate as? DocumentWindow)?.showTerminal() else { return }
		let title = (["compose", arguments[0]] + names).joined(separator: " ")
		let command = ProjectRun.Command(title: title, executable: docker.path,
		                                 arguments: ["compose"] + arguments + names, directory: project.url)
		terminal.run(command, environment: docker.environment) { [weak self] _ in self?.changed() }
		terminal.focus()
	}

	/// Compose reads the files from disk.
	private func saveProject() -> Bool {
		guard let name = project.saveEditedFiles() else { return true }
		alert(Strings.run.saveFirst(name: name), detail: "")
		return false
	}

	private func alert(_ title: String, detail: String) {
		guard let window = view.window else { return }
		let alert = NSAlert()
		alert.messageText = title
		alert.informativeText = detail
		alert.beginSheetModal(for: window)
	}

	/// Reads the files as they are now and asks first when a service reaches out of its
	/// container.
	@objc private func up(_ sender: Any?) {
		guard project.isTrusted, !checking, let docker, saveProject() else { return }
		let names = selectedServices.map(\.name)
		let root = project.url
		checking = true
		update()
		Task {
			let result = await Task.detached(priority: .userInitiated) { docker.composeConfiguration(root) }.value
			checking = false
			update()
			guard project.isTrusted else { return }
			switch result {
			case .failure(let failure): alert(Strings.docker.failed, detail: failure.message)
			case .success(let declared):
				// Compose starts the services the chosen ones depend on too, so all are listed.
				let risks = declared.flatMap { service in service.risks.map { service.name + ": " + Self.describe($0) } }
				confirmUp(risks) { self.compose(["up", "-d"], services: names) }
			}
		}
	}

	private func confirmUp(_ risks: [String], start: @escaping () -> Void) {
		guard !risks.isEmpty else { return start() }
		guard let window = view.window else { return }
		let alert = NSAlert()
		alert.alertStyle = .warning
		alert.messageText = Strings.docker.riskQuestion
		var lines = Array(risks.prefix(15))
		if risks.count > lines.count { lines.append("…") }
		alert.informativeText = Strings.docker.riskDetail + "\n\n" + lines.joined(separator: "\n")
		alert.addButton(withTitle: Strings.docker.startAnyway)
		alert.addButton(withTitle: Strings.common.cancel)
		// Return cancels.
		alert.buttons[0].keyEquivalent = ""
		alert.buttons[1].keyEquivalent = "\r"
		alert.beginSheetModal(for: window) { response in
			if response == .alertFirstButtonReturn { start() }
		}
	}

	private static func describe(_ risk: Compose.Risk) -> String {
		switch risk {
		case .privileged: Strings.docker.riskPrivileged
		case .host(let key): Strings.docker.riskHost(setting: key)
		case .capability(let name): Strings.docker.riskCapability(name: name)
		case .device(let path): Strings.docker.riskDevice(path: path)
		case .unconfined(let option): Strings.docker.riskUnconfined(option: option)
		case .mount(let path): Strings.docker.riskMount(path: path)
		}
	}

	@objc private func stopServices(_ sender: Any?) { compose(["stop"], services: selectedServices.map(\.name)) }

	@objc private func restart(_ sender: Any?) { compose(["restart"], services: selectedServices.map(\.name)) }

	@objc private func buildServices(_ sender: Any?) {
		guard saveProject() else { return }
		compose(["build"], services: selectedServices.map(\.name))
	}

	/// The whole application; volumes stay.
	@objc private func down(_ sender: Any?) {
		guard let window = view.window, project.isTrusted else { return }
		let alert = NSAlert()
		alert.messageText = Strings.docker.downQuestion
		alert.informativeText = Strings.docker.downDetail(count: services.count { $0.state != nil })
		alert.addButton(withTitle: "Down").hasDestructiveAction = true
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { [weak self] response in
			if response == .alertFirstButtonReturn { self?.compose(["down"], services: []) }
		}
	}

	@objc private func logs(_ sender: Any?) {
		guard state == .ready else { return }
		let targets = selectedServices.isEmpty ? services : selectedServices
		guard targets.contains(where: { $0.state != nil }) else { return }
		compose(["logs", "--follow", "--tail", "500"], services: selectedServices.map(\.name))
	}

	@objc private func shell(_ sender: Any?) {
		guard let service = shellService else { return }
		// `sh` is in nearly every image.
		compose(["exec"], services: [service.name, "sh"])
	}

	@objc private func refreshClicked(_ sender: Any?) {
		watchStarted = .distantPast
		refresh()
	}

	// MARK: Table

	func numberOfRows(in tableView: NSTableView) -> Int { services.count }

	func tableViewSelectionDidChange(_ notification: Notification) { update() }

	func menuNeedsUpdate(_ menu: NSMenu) {
		menu.removeAllItems()
		let row = table.clickedRow
		guard services.indices.contains(row) else { return }
		if !table.selectedRowIndexes.contains(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
		menu.autoenablesItems = false
		for button in [upButton, stopButton, restartButton, buildButton, logsButton, shellButton] {
			let item = menu.addItem(withTitle: button.title, action: button.action, keyEquivalent: "")
			item.target = self
			item.isEnabled = button.isEnabled
		}
	}

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		let id = NSUserInterfaceItemIdentifier("ServiceRow")
		let cell = tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView ?? FindInFiles.cell(id, icon: true)
		let service = services[row]
		let (symbol, color) = service.isRunning ? ("circle.fill", NSColor.systemGreen)
			: service.state == nil ? ("circle.dashed", .secondaryLabelColor) : ("stop.circle", .secondaryLabelColor)
		cell.imageView?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
			.withSymbolConfiguration(.init(paletteColors: [color]))
		let small = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
		let text = NSMutableAttributedString(string: service.name, attributes: [.font: small])
		let detail = [service.state == nil ? Strings.docker.notCreated : service.status, service.ports.joined(separator: ", ")]
			.filter { !$0.isEmpty }.joined(separator: "  ")
		text.append(NSAttributedString(string: "  " + detail,
		                               attributes: [.font: small, .foregroundColor: NSColor.secondaryLabelColor]))
		cell.textField?.attributedStringValue = text
		cell.toolTip = text.string
		cell.setAccessibilityLabel(text.string)
		return cell
	}
}
