import AppKit
import MinorUI

/// Docker: a section of the bottom panel with the services of the project's Compose
/// application, and the containers and images of the engine. Compose commands, logs and
/// shells run in tabs of the terminal. The lists follow Docker's events while on screen.
/// Nothing runs in Restricted Mode.
@MainActor
final class DockerPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
	/// How soon the watch of Docker's events may start again.
	private static let watchPause: TimeInterval = 5
	/// Between two measurements of what the containers use.
	private static let usagePause: Duration = .seconds(5)

	private enum Mode: Int { case services, containers, images }

	let view = PanelContentView()
	private let project: Project
	private let status = NSTextField(labelWithString: "")
	private let table = ActionTable()
	private let modePicker = NSSegmentedControl(labels: [Strings.docker.services, Strings.docker.containers, Strings.docker.images],
	                                            trackingMode: .selectOne, target: nil, action: nil)
	private let upButton = NSButton(title: "Up", target: nil, action: nil)
	private let startButton = NSButton(title: "Start", target: nil, action: nil)
	private let stopButton = NSButton(title: "Stop", target: nil, action: nil)
	private let restartButton = NSButton(title: "Restart", target: nil, action: nil)
	private let downButton = NSButton(title: "Down", target: nil, action: nil)
	private let buildButton = NSButton(title: "Build", target: nil, action: nil)
	private let logsButton = NSButton(title: Strings.docker.logs, target: nil, action: nil)
	private let shellButton = NSButton(title: "Shell", target: nil, action: nil)
	private let removeButton = NSButton(title: Strings.docker.remove.withEllipsis, target: nil, action: nil)
	private let refreshButton = NSButton(title: Strings.common.refresh, target: nil, action: nil)

	private enum State: Equatable {
		case restricted, loading, notInstalled, noComposeFile, ready
		case stopped(String)
		case failed(String)
	}

	private var state = State.loading
	private var mode = Mode.services
	private var services: [Compose.Service] = []
	private var containers: [DockerContainer] = []
	private var images: [DockerImage] = []
	/// By container ID.
	private var usage: [String: DockerUsage] = [:]
	private var measuring: Task<Void, Never>?
	/// A command of a container or an image is running.
	private var busy = false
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
		MinorMetrics.list.apply(to: table)
		table.allowsMultipleSelection = true
		table.dataSource = self
		table.delegate = self
		table.target = self
		table.doubleAction = #selector(logs(_:))
		table.onReturn = { [weak self] in self?.logs(nil) }
		modePicker.selectedSegment = mode.rawValue
		modePicker.controlSize = .small
		modePicker.target = self
		modePicker.action = #selector(modePicked(_:))
		modePicker.setAccessibilityLabel("Docker")
		let menu = NSMenu()
		menu.delegate = self
		table.menu = menu
		let list = NSScrollView()
		list.documentView = table
		list.hasVerticalScroller = true
		list.autohidesScrollers = true
		list.drawsBackground = false

		let buttons = [upButton, startButton, stopButton, restartButton, downButton, buildButton, logsButton, shellButton,
		               removeButton, refreshButton]
		let actions = [#selector(up(_:)), #selector(startContainers(_:)), #selector(stopClicked(_:)),
		               #selector(restartClicked(_:)), #selector(down(_:)), #selector(buildServices(_:)), #selector(logs(_:)),
		               #selector(shell(_:)), #selector(remove(_:)), #selector(refreshClicked(_:))]
		for (button, action) in zip(buttons, actions) {
			button.target = self
			button.action = action
			button.controlSize = .small
		}
		let header = NSStackView(views: [modePicker] + buttons)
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

	/// Ends the watch and the measuring (the panel is hidden or the project closes).
	func stop() {
		measuring?.cancel()
		measuring = nil
		watch?.cancel()
		watch = nil
		watchStarted = .distantPast
	}

	// MARK: Status

	/// What one reading of Docker found.
	private nonisolated struct Reading: Sendable {
		var state = State.ready
		var services: [Compose.Service] = []
		var containers: [DockerContainer] = []
		var images: [DockerImage] = []
	}

	private nonisolated static func read(_ tool: DockerTool?, _ mode: Mode, root: URL) -> Reading {
		guard let tool else { return Reading(state: .notInstalled) }
		if case .failure(let failure) = tool.engineVersion() { return Reading(state: .stopped(failure.message)) }
		var reading = Reading()
		var failure: DockerFailure?
		switch mode {
		case .services:
			guard Compose.isConfigured(root) else { return Reading(state: .noComposeFile) }
			switch tool.composeServices(root) {
			case .success(let services): reading.services = services
			case .failure(let found): failure = found
			}
		case .containers:
			switch tool.containers() {
			case .success(let containers): reading.containers = containers
			case .failure(let found): failure = found
			}
		case .images:
			switch tool.images() {
			case .success(let images): reading.images = images
			case .failure(let found): failure = found
			}
		}
		if let failure { reading.state = .failed(failure.message) }
		return reading
	}

	/// Reads the shown list again, only while the panel is on screen.
	func refresh() {
		guard project.isTrusted else {
			services = []
			containers = []
			images = []
			usage = [:]
			state = .restricted
			return show()
		}
		guard view.window != nil else { return }
		guard !refreshing else { return refreshAgain = true }
		refreshing = true
		Task {
			let (login, environment) = await project.toolEnvironment()
			let tool = login.which("docker").map { DockerTool(path: $0, environment: environment) }
			let root = project.url, mode = mode
			let reading = await Task.detached(priority: .userInitiated) { Self.read(tool, mode, root: root) }.value
			refreshing = false
			if project.isTrusted, mode == self.mode {
				docker = tool
				let selected = selectedIDs
				state = reading.state
				services = reading.services
				containers = reading.containers
				images = reading.images
				show()
				table.selectRowIndexes(IndexSet(rowIDs.indices.filter { selected.contains(rowIDs[$0]) }),
				                       byExtendingSelection: false)
				startWatch()
				startMeasuring()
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

	/// Asks what the containers use, as long as they are on screen.
	private func startMeasuring() {
		guard mode == .containers, view.window != nil, measuring == nil, containers.contains(where: \.isRunning),
		      let docker else { return }
		measuring = Task { [weak self] in
			while !Task.isCancelled {
				// Nobody looks at a window that is covered or minimized.
				if self?.view.window?.occlusionState.contains(.visible) == false {
					try? await Task.sleep(for: Self.usagePause)
					continue
				}
				let result = await Task.detached(priority: .utility) { docker.usage() }.value
				guard !Task.isCancelled, let self, case .success(let usage) = result else { break }
				self.usage = usage
				let selected = table.selectedRowIndexes
				table.reloadData()
				table.selectRowIndexes(selected, byExtendingSelection: false)
				try? await Task.sleep(for: Self.usagePause)
			}
			if !Task.isCancelled { self?.measuring = nil }
		}
	}

	@objc private func modePicked(_ sender: Any?) {
		guard let picked = Mode(rawValue: modePicker.selectedSegment), picked != mode else { return }
		mode = picked
		measuring?.cancel()
		measuring = nil
		state = project.isTrusted ? .loading : .restricted
		(services, containers, images) = ([], [], [])
		show()
		refresh()
	}

	private func show() {
		table.setAccessibilityLabel(modePicker.label(forSegment: mode.rawValue))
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
			status.stringValue = switch mode {
			case .services:
				Strings.docker.runningCount(count: services.count, running: services.count { $0.isRunning })
			case .containers:
				Strings.docker.containersRunning(count: containers.count, running: containers.count { $0.isRunning })
			case .images: Strings.docker.imageCount(count: images.count)
			}
		}
		if busy { status.stringValue = Strings.docker.working }
		if status.stringValue != old { NSAccessibility.post(element: status, notification: .valueChanged) }
		updateButtons()
	}

	private func updateButtons() {
		let shown: [NSButton] = switch mode {
		case .services: [upButton, stopButton, restartButton, downButton, buildButton, logsButton, shellButton]
		case .containers: [startButton, stopButton, restartButton, logsButton, shellButton, removeButton]
		case .images: [removeButton]
		}
		for button in [upButton, startButton, stopButton, restartButton, downButton, buildButton, logsButton, shellButton,
		               removeButton] {
			button.isHidden = !shown.contains(button)
		}
		let ready = state == .ready
		refreshButton.isEnabled = state != .restricted
		shellButton.isEnabled = shellTarget != nil
		switch mode {
		case .services:
			let targets = selectedServices.isEmpty ? services : selectedServices
			let anyRunning = ready && targets.contains { $0.isRunning }
			upButton.isEnabled = ready && !checking
			buildButton.isEnabled = ready
			stopButton.isEnabled = anyRunning
			restartButton.isEnabled = ready && targets.contains { $0.state != nil }
			downButton.isEnabled = ready && services.contains { $0.state != nil }
			logsButton.isEnabled = ready && targets.contains { $0.state != nil }
		case .containers:
			// Containers of other projects too, so only chosen ones.
			let chosen = ready && !busy ? selectedContainers : []
			startButton.isEnabled = chosen.contains { !$0.isActive }
			stopButton.isEnabled = chosen.contains { $0.isActive }
			restartButton.isEnabled = !chosen.isEmpty
			removeButton.isEnabled = !chosen.isEmpty
			logsButton.isEnabled = ready && selectedContainers.count == 1
		case .images:
			removeButton.isEnabled = ready && !busy && !selectedImages.isEmpty
		}
	}

	// MARK: Commands

	private var selectedServices: [Compose.Service] {
		table.selectedRowIndexes.filter { services.indices.contains($0) }.map { services[$0] }
	}

	private var selectedContainers: [DockerContainer] {
		table.selectedRowIndexes.filter { containers.indices.contains($0) }.map { containers[$0] }
	}

	private var selectedImages: [DockerImage] {
		table.selectedRowIndexes.filter { images.indices.contains($0) }.map { images[$0] }
	}

	/// What stays selected when the list is read again.
	private var rowIDs: [String] {
		switch mode {
		case .services: services.map(\.name)
		case .containers: containers.map(\.id)
		case .images: images.map { $0.id + " " + $0.reference }
		}
	}

	private var selectedIDs: Set<String> {
		let ids = rowIDs
		return Set(table.selectedRowIndexes.filter { ids.indices.contains($0) }.map { ids[$0] })
	}

	/// The one running service or container a shell opens in.
	private var shellTarget: String? {
		guard state == .ready else { return nil }
		switch mode {
		case .services:
			let candidates = selectedServices.isEmpty ? services : selectedServices
			return candidates.count == 1 && candidates[0].isRunning ? candidates[0].name : nil
		case .containers:
			let chosen = selectedContainers
			return chosen.count == 1 && chosen[0].isRunning ? chosen[0].id : nil
		case .images: return nil
		}
	}

	/// Runs `docker compose …` in a terminal tab named after the command.
	private func compose(_ arguments: [String], services names: [String]) {
		let title = (["compose", arguments[0]] + names).joined(separator: " ")
		// A service name may start with "-", which is allowed in a Compose file.
		runInTerminal(["compose"] + arguments + (names.isEmpty ? [] : ["--"] + names), title: title)
	}

	private func runInTerminal(_ arguments: [String], title: String) {
		guard project.isTrusted, let docker,
		      let terminal = (view.window?.delegate as? DocumentWindow)?.showTerminal() else { return }
		let command = ProjectRun.Command(title: title, executable: docker.path, arguments: arguments, directory: project.url)
		terminal.run(command, environment: docker.environment) { [weak self] _ in
			self?.project.loadMissingPHPStubs()
			self?.changed()
		}
		terminal.focus()
	}

	/// Runs a command of containers or images behind the panel and shows its failure.
	private func perform(_ command: @escaping @Sendable (DockerTool) -> Result<Void, DockerFailure>) {
		guard project.isTrusted, !busy, let docker else { return }
		busy = true
		update()
		Task {
			let result = await Task.detached(priority: .userInitiated) { command(docker) }.value
			busy = false
			update()
			if case .failure(let failure) = result { alert(Strings.docker.failed, detail: failure.message) }
			refresh()
		}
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
		let names = selectedServices.map(\.name)
		confirmingRisks(Strings.docker.riskQuestion, button: Strings.docker.startAnyway) { [weak self] in
			self?.compose(["up", "-d"], services: names)
		}
	}

	private func confirmingRisks(_ question: String, button: String, run: @escaping () -> Void) {
		guard project.isTrusted, !checking, let docker, saveProject() else { return }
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
				// Compose takes the services the chosen ones depend on too, so all are listed.
				let risks = declared.flatMap { service in service.risks.map { service.name + ": " + Self.describe($0) } }
				confirm(risks, question: question, button: button, run: run)
			}
		}
	}

	private func confirm(_ risks: [String], question: String, button: String, run: @escaping () -> Void) {
		guard !risks.isEmpty else { return run() }
		guard let window = view.window else { return }
		let alert = NSAlert()
		alert.alertStyle = .warning
		alert.messageText = question
		alert.informativeText = Strings.docker.riskDetail
		// Every risk is listed, so that harmless ones cannot push a dangerous one out of sight.
		let scroll = NSTextView.scrollableTextView()
		scroll.frame = NSRect(x: 0, y: 0, width: 420, height: 160)
		if let text = scroll.documentView as? NSTextView {
			text.isEditable = false
			text.string = risks.map { $0.components(separatedBy: .newlines).joined(separator: " ") }.joined(separator: "\n")
		}
		alert.accessoryView = scroll
		alert.addButton(withTitle: button)
		alert.addButton(withTitle: Strings.common.cancel)
		// Return cancels.
		alert.buttons[0].keyEquivalent = ""
		alert.buttons[1].keyEquivalent = "\r"
		alert.beginSheetModal(for: window) { response in
			if response == .alertFirstButtonReturn { run() }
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
		case .provider(let name): Strings.docker.riskProvider(name: name)
		case .build(let path): Strings.docker.riskBuild(path: path)
		case .sshAgent: Strings.docker.riskSSHAgent
		}
	}

	@objc private func startContainers(_ sender: Any?) { change("start", selectedContainers.filter { !$0.isActive }) }

	@objc private func stopClicked(_ sender: Any?) {
		if mode == .services {
			compose(["stop"], services: selectedServices.map(\.name))
		} else {
			change("stop", selectedContainers.filter { $0.isActive })
		}
	}

	@objc private func restartClicked(_ sender: Any?) {
		if mode == .services {
			compose(["restart"], services: selectedServices.map(\.name))
		} else {
			change("restart", selectedContainers)
		}
	}

	private func change(_ action: String, _ targets: [DockerContainer]) {
		let ids = targets.map(\.id)
		guard !ids.isEmpty else { return }
		perform { $0.change(action, containers: ids) }
	}

	/// Says what goes away before it does.
	@objc private func remove(_ sender: Any?) {
		if mode == .containers {
			let chosen = selectedContainers
			guard !chosen.isEmpty else { return }
			let running = chosen.contains { $0.isActive }
			var detail = [Strings.docker.removeContainersDetail]
			if running { detail.append(Strings.docker.removeRunning) }
			detail.append(Self.list(chosen.map { $0.name + " — " + $0.status }))
			confirmRemoval(Strings.docker.removeContainers(count: chosen.count), detail: detail.joined(separator: "\n\n")) {
				let ids = chosen.map(\.id)
				self.perform { $0.remove(containers: ids, running: running) }
			}
		} else if mode == .images, let docker {
			let chosen = selectedImages
			guard !chosen.isEmpty else { return }
			let references = chosen.map(\.reference)
			Task {
				let used = await Task.detached(priority: .userInitiated) {
					Set(references.flatMap { docker.containers(using: $0) }).sorted()
				}.value
				var detail = [Strings.docker.removeImagesDetail, Self.list(references)]
				if !used.isEmpty { detail.append(Strings.docker.imagesUsed + "\n" + Self.list(used)) }
				confirmRemoval(Strings.docker.removeImages(count: chosen.count), detail: detail.joined(separator: "\n\n")) {
					self.perform { $0.remove(images: references) }
				}
			}
		}
	}

	private static func list(_ items: [String]) -> String {
		(items.prefix(10) + (items.count > 10 ? ["…"] : [])).joined(separator: "\n")
	}

	private func confirmRemoval(_ title: String, detail: String, remove: @escaping () -> Void) {
		guard let window = view.window, project.isTrusted else { return }
		let alert = NSAlert()
		alert.messageText = title
		alert.informativeText = detail
		alert.addButton(withTitle: Strings.docker.remove).hasDestructiveAction = true
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { response in
			if response == .alertFirstButtonReturn { remove() }
		}
	}

	@objc private func buildServices(_ sender: Any?) {
		let names = selectedServices.map(\.name)
		confirmingRisks(Strings.docker.buildRiskQuestion, button: Strings.docker.buildAnyway) { [weak self] in
			self?.compose(["build"], services: names)
		}
	}

	/// The whole application. Volumes stay.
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
		switch mode {
		case .services:
			let targets = selectedServices.isEmpty ? services : selectedServices
			guard targets.contains(where: { $0.state != nil }) else { return }
			compose(["logs", "--follow", "--tail", "500"], services: selectedServices.map(\.name))
		case .containers:
			let chosen = selectedContainers
			guard chosen.count == 1 else { return }
			runInTerminal(["logs", "--follow", "--tail", "500", chosen[0].id], title: "logs " + chosen[0].name)
		case .images: break
		}
	}

	@objc private func shell(_ sender: Any?) {
		guard let target = shellTarget else { return }
		// `sh` is in nearly every image.
		if mode == .services {
			compose(["exec"], services: [target, "sh"])
		} else if let container = selectedContainers.first {
			runInTerminal(["exec", "--interactive", "--tty", target, "sh"], title: "exec " + container.name)
		}
	}

	@objc private func refreshClicked(_ sender: Any?) {
		watchStarted = .distantPast
		refresh()
	}

	// MARK: Table

	func numberOfRows(in tableView: NSTableView) -> Int { rowIDs.count }

	func tableViewSelectionDidChange(_ notification: Notification) { update() }

	func menuNeedsUpdate(_ menu: NSMenu) {
		menu.removeAllItems()
		let row = table.clickedRow
		guard rowIDs.indices.contains(row) else { return }
		if !table.selectedRowIndexes.contains(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
		menu.autoenablesItems = false
		for button in [upButton, startButton, stopButton, restartButton, buildButton, logsButton, shellButton, removeButton]
		where !button.isHidden {
			let item = menu.addItem(withTitle: button.title, action: button.action, keyEquivalent: "")
			item.target = self
			item.isEnabled = button.isEnabled
		}
		MenuIcons.apply(to: menu)
	}

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		let id = NSUserInterfaceItemIdentifier("DockerRow")
		let cell = tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView ?? ResultsPanel.cell(id, icon: true)
		let name: String, details: [String]
		let symbol: String, color: NSColor
		switch mode {
		case .services:
			let service = services[row]
			name = service.name
			details = [service.state == nil ? Strings.docker.notCreated : service.status, service.ports.joined(separator: ", ")]
			(symbol, color) = Self.look(running: service.isRunning, exists: service.state != nil)
		case .containers:
			let container = containers[row]
			name = container.name
			let used = container.isRunning ? usage[container.id] : nil
			details = [container.status, used.map { "CPU " + $0.processor + ", " + $0.memory } ?? "", container.image,
			           container.ports]
			(symbol, color) = Self.look(running: container.isRunning, exists: true)
		case .images:
			let image = images[row]
			name = image.repository == "<none>" ? image.id : image.reference
			details = [image.size, image.age]
			(symbol, color) = ("square.stack.3d.up", .secondaryLabelColor)
		}
		cell.imageView?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
			.withSymbolConfiguration(.init(paletteColors: [color]))
		let font = MinorMetrics.list.font
		let text = NSMutableAttributedString(string: name, attributes: [.font: font])
		text.append(NSAttributedString(string: "  " + details.filter { !$0.isEmpty }.joined(separator: "  "),
		                               attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
		cell.textField?.attributedStringValue = text
		cell.toolTip = text.string
		cell.setAccessibilityLabel(text.string)
		return cell
	}

	private static func look(running: Bool, exists: Bool) -> (String, NSColor) {
		if running { return ("circle.fill", .systemGreen) }
		return (exists ? "stop.circle" : "circle.dashed", .secondaryLabelColor)
	}
}
