import AppKit

/// Language Servers section of the bottom panel (shared by the project's tabs): the state of
/// gopls or the server of TypeScript, Restart, Install when it is missing, and its log. Once both were needed
/// a control on the left chooses between them.
@MainActor
final class LanguageServersPanel {
	let view = NSView()
	private let servers: ProjectLanguageServers
	private var services: LanguageServices
	private let choice: NSSegmentedControl
	private let title = NSTextField(labelWithString: "")
	private let install = NSButton(title: Strings.languageServers.install, target: nil, action: nil)
	private let restart = NSButton(title: Strings.languageServers.restart, target: nil, action: nil)
	private let textView = NSTextView()
	private let scrollView = NSScrollView()
	private var pending: [String] = []

	init(servers: ProjectLanguageServers) {
		self.servers = servers
		services = servers.shown ?? servers.all[0]
		choice = NSSegmentedControl(labels: servers.all.map(\.kind.name), trackingMode: .selectOne, target: nil, action: nil)
		choice.controlSize = .small
		choice.setAccessibilityLabel(Strings.panel.languageServers)
		title.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		title.textColor = .secondaryLabelColor
		title.lineBreakMode = .byTruncatingTail
		title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		for button in [install, restart] {
			button.controlSize = .small
			button.bezelStyle = .push
			button.target = self
		}
		install.action = #selector(installServer(_:))
		restart.action = #selector(restartServer(_:))

		textView.isEditable = false
		textView.isSelectable = true
		textView.isRichText = false
		textView.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
		textView.textColor = .labelColor
		textView.drawsBackground = false
		textView.textContainerInset = NSSize(width: 6, height: 4)
		textView.isVerticallyResizable = true
		textView.autoresizingMask = [.width]
		textView.textContainer?.widthTracksTextView = true
		textView.setAccessibilityLabel(Strings.languageServers.log)
		scrollView.documentView = textView
		scrollView.hasVerticalScroller = true
		scrollView.autohidesScrollers = true
		scrollView.drawsBackground = false

		let header = NSStackView(views: [choice, title, install, restart])
		header.spacing = 8
		header.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 10)
		for v in [header, scrollView] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			view.addSubview(v)
		}
		NSLayoutConstraint.activate([
			header.topAnchor.constraint(equalTo: view.topAnchor),
			header.leadingAnchor.constraint(equalTo: view.leadingAnchor),
			header.trailingAnchor.constraint(equalTo: view.trailingAnchor),
			scrollView.topAnchor.constraint(equalTo: header.bottomAnchor),
			scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
			scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
			scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
		])

		choice.target = self
		choice.action = #selector(chosen(_:))
		for services in servers.all {
			services.onLog = { [weak self, weak services] line in
				if let self, services === self.services { append(line) }
			}
			services.onUpdate.append { [weak self, weak services] in
				guard let self, let services else { return }
				// Nothing to see of the other one.
				if services.status != .idle, self.services.status == .idle, self.services.log.isEmpty { show(services) } else { update() }
			}
		}
		show(services)
	}

	func show(_ services: LanguageServices) {
		self.services = services
		choice.selectedSegment = servers.all.firstIndex { $0 === services } ?? 0
		pending = []
		textView.string = services.log.map { $0 + "\n" }.joined()
		update()
		textView.scrollToEndOfDocument(nil)
	}

	@objc private func chosen(_ sender: Any?) { show(servers.all[choice.selectedSegment]) }

	/// Log lines arrive in bursts: they are added once per pass of the run loop.
	private func append(_ line: String) {
		pending.append(line)
		guard pending.count == 1 else { return }
		DispatchQueue.main.async { [weak self] in
			MainActor.assumeIsolated { self?.flush() }
		}
	}

	private func flush() {
		guard let storage = textView.textStorage, !pending.isEmpty else { return }
		let atEnd = scrollView.contentView.bounds.maxY >= textView.frame.maxY - 20
		let attributes: [NSAttributedString.Key: Any] = [.font: textView.font ?? .monospacedSystemFont(ofSize: 12, weight: .regular), .foregroundColor: NSColor.labelColor]
		storage.append(NSAttributedString(string: pending.map { $0 + "\n" }.joined(), attributes: attributes))
		pending = []
		// Same limit as the log itself: the oldest lines go.
		let lines = storage.string.utf16.count
		if lines > 2_000_000 { storage.deleteCharacters(in: NSRange(location: 0, length: lines - 1_500_000)) }
		if atEnd { textView.scrollToEndOfDocument(nil) }
	}

	private func update() {
		let status = services.status
		let used = servers.all.count { $0.status != .idle || !$0.log.isEmpty }
		choice.isHidden = used < 2
		title.stringValue = (used < 2 ? services.kind.name + " — " : "") + Self.describe(services)
		install.isHidden = status != .missing(canInstall: true)
		switch status {
		case .server:
			restart.title = Strings.languageServers.restart
			restart.isHidden = false
		case .missing:
			restart.title = Strings.common.checkAgain // after installing it by hand
			restart.isHidden = false
		default:
			restart.isHidden = true
		}
	}

	/// The state in words, for the panel and the status bar tooltip.
	static func describe(_ services: LanguageServices) -> String {
		let isGo = services.kind == .go
		return switch services.status {
		case .idle: isGo ? Strings.languageServers.startsWithGoFile : Strings.languageServers.startsWithTypeScriptFile
		case .locating: Strings.languageServers.lookingForServer(name: services.kind.name)
		case .missing(true): Strings.languageServers.notInstalled
		case .missing(false): isGo ? Strings.languageServers.notInstalledNoGo : Strings.languageServers.notInstalledNoNode(version: TypeScriptServer.minimumNode)
		case .installing: Strings.languageServers.installing
		case .server(.starting): Strings.languageServers.starting
		case .server(.restarting(let attempt)): Strings.languageServers.restartingAfterCrash(attempt: attempt)
		case .server(.running): services.progress.text ?? Strings.languageServers.running
		case .server(.stopped): Strings.languageServers.stopped
		case .server(.failed): Strings.languageServers.stoppedAfterCrashes
		}
	}

	@objc private func restartServer(_ sender: Any?) { services.restart() }

	@objc private func installServer(_ sender: Any?) {
		guard let window = view.window else { return }
		Self.confirmInstall(services, in: window)
	}

	/// Asks before downloading the server from the internet.
	static func confirmInstall(_ services: LanguageServices, in window: NSWindow) {
		let alert = NSAlert()
		alert.messageText = Strings.languageServers.installServer(name: services.kind.name)
		alert.informativeText = switch services.kind {
		case .go: Strings.languageServers.installGoplsInfo(command: "go " + Gopls.installArguments.joined(separator: " "))
		case .typeScript: Strings.languageServers.installTypeScriptInfo(packages: TypeScriptServer.packages)
		}
		alert.addButton(withTitle: Strings.languageServers.install)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { response in
			guard response == .alertFirstButtonReturn else { return }
			MainActor.assumeIsolated { services.install() }
		}
	}
}
