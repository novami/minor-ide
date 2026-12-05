import AppKit
import Carbon

/// The project's shells in the bottom panel (2b.4), shared by the project's tabs (the tab in
/// front shows them). Each is a login shell of the user started in the project folder, so
/// PATH and the rest of the environment come from the user's own profile. Several shells
/// are tabs in a strip above the terminal. `exit` closes one.
///
/// Restricted Mode: the shell does not start by itself, because a prompt theme may run Git
/// in the folder (and Git can run code from an untrusted repository's config).
@MainActor
final class ProjectTerminal: NSObject {
	let view = NSView()
	private let project: Project
	private let strip = NSSegmentedControl()
	private let content = NSView()
	private struct Session {
		let view: TerminalView
		var title: String?
		/// Set for a tab running a command of the Run menu instead of a shell.
		var command: ProjectRun.Command?
		/// The exit status of a finished command. Its tab stays with the output.
		var status: Int32?
		/// Told once how a command ended: its exit status, or nil when its tab went away first.
		var onEnd: (@MainActor (Int32?) -> Void)?
	}

	private var sessions: [Session] = []
	private var current = 0
	private var placeholder: NSView?
	private var stripHeight: NSLayoutConstraint!
	private var opened = 0

	init(project: Project) {
		self.project = project
		super.init()
		view.setAccessibilityElement(false)
		buildStrip()
		if project.isTrusted { start() } else { showPlaceholder(exited: false) }
		project.onTrustChange.append { [weak self] in
			guard let self else { return }
			guard self.project.isTrusted else { return self.closeCommands() }
			guard self.sessions.isEmpty, self.placeholder != nil else { return }
			self.start()
		}
		NotificationCenter.default.addObserver(self, selector: #selector(fontChanged(_:)), name: .editorFontDidChange, object: nil)
	}

	private func buildStrip() {
		strip.segmentStyle = .automatic
		strip.controlSize = .small
		strip.trackingMode = .selectOne
		strip.target = self
		strip.action = #selector(tabPicked(_:))
		strip.setAccessibilityLabel(Strings.terminal.tabs)
		let add = NSButton(image: NSImage.symbol("plus", Strings.menu.newTerminalTab), target: self, action: #selector(addClicked(_:)))
		add.isBordered = false
		add.controlSize = .small
		add.toolTip = Strings.menu.newTerminalTab
		let close = NSButton(image: NSImage.symbol("xmark", Strings.terminal.closeTab), target: self, action: #selector(closeClicked(_:)))
		close.isBordered = false
		close.controlSize = .small
		close.toolTip = Strings.terminal.closeTab
		// Many tabs shorten their labels instead of pushing the buttons out of sight.
		strip.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		let bar = NSStackView(views: [strip, add, close, NSView()])
		bar.spacing = 6
		bar.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
		for v in [bar, content] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			view.addSubview(v)
		}
		stripHeight = bar.heightAnchor.constraint(equalToConstant: 0)
		bar.clipsToBounds = true
		NSLayoutConstraint.activate([
			bar.topAnchor.constraint(equalTo: view.topAnchor),
			bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
			bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
			stripHeight,
			content.topAnchor.constraint(equalTo: bar.bottomAnchor),
			content.leadingAnchor.constraint(equalTo: view.leadingAnchor),
			content.trailingAnchor.constraint(equalTo: view.trailingAnchor),
			content.bottomAnchor.constraint(equalTo: view.bottomAnchor),
		])
	}

	var isRunning: Bool { !sessions.isEmpty }

	/// Puts the keyboard focus into the terminal (blinking cursor, ready to type).
	func focus() {
		guard sessions.indices.contains(current), let window = view.window else { return }
		window.makeFirstResponder(sessions[current].view)
	}

	/// Starts another shell as a new tab (also the first one).
	func start() {
		let term = makeView()
		opened += 1
		sessions.append(Session(view: term))
		select(sessions.count - 1)
		let shell = Self.loginShell
		term.startProcess(executable: shell, args: [], environment: Self.environment(),
		                  execName: "-" + (shell as NSString).lastPathComponent, // login shell
		                  currentDirectory: project.url.path)
	}

	/// Runs a command in its own tab, in place of an earlier one with the same title.
	func run(_ command: ProjectRun.Command, environment: [String: String], onEnd: (@MainActor (Int32?) -> Void)? = nil) {
		let term = makeView()
		let session = Session(view: term, command: command, onEnd: onEnd)
		if let i = sessions.firstIndex(where: { $0.command?.title == command.title }) {
			end(sessions[i])
			sessions[i] = session
			select(i)
		} else {
			sessions.append(session)
			select(sessions.count - 1)
		}
		// The program gets the size of the shown terminal.
		view.layoutSubtreeIfNeeded()
		term.startProcess(executable: command.executable, args: command.arguments, environment: Self.environment(environment),
		                  execName: nil, currentDirectory: command.directory.path)
	}

	private func makeView() -> TerminalView {
		placeholder?.removeFromSuperview()
		placeholder = nil
		let term = TerminalView(frame: content.bounds)
		term.delegate = self
		term.font = EditorView.editorFont
		term.applyColors()
		return term
	}

	/// Ends the process of a tab that goes away, with the processes a command started.
	private func end(_ session: Session) {
		session.view.delegate = nil
		guard session.status == nil else { return }
		let pid = session.view.shellPid
		if session.command != nil, pid > 0 { kill(-pid, SIGTERM) }
		session.view.terminate()
		session.onEnd?(nil)
	}

	private func remove(at index: Int) {
		let hadFocus = view.window?.firstResponder === sessions[index].view
		let selected = index < current ? current - 1 : current
		sessions.remove(at: index)
		if sessions.isEmpty {
			showPlaceholder(exited: project.isTrusted)
			if hadFocus { view.window?.makeFirstResponder(nil) }
			return
		}
		select(min(selected, sessions.count - 1))
		if hadFocus { focus() }
	}

	/// Restricted Mode: nothing of the project keeps running from the Run menu.
	private func closeCommands() {
		for i in sessions.indices.reversed() where sessions[i].command != nil {
			end(sessions[i])
			remove(at: i)
		}
	}

	private func select(_ index: Int) {
		current = index
		fill(with: sessions[index].view)
		updateStrip()
	}

	private func updateStrip() {
		strip.segmentCount = sessions.count
		for (i, s) in sessions.enumerated() {
			strip.setLabel(label(of: s, number: i + 1), forSegment: i)
			strip.setWidth(0, forSegment: i)
		}
		if sessions.indices.contains(current) { strip.selectedSegment = current }
		// A single shell needs no strip, a command shows its name and state there.
		stripHeight.constant = sessions.count > 1 || sessions.contains { $0.command != nil } ? 28 : 0
	}

	private func label(of session: Session, number: Int) -> String {
		guard let command = session.command else { return session.title ?? Strings.terminal.shellNumber(number: number) }
		return switch session.status {
		case nil: command.title
		case 0: "✓ " + command.title
		default: "✗ " + command.title
		}
	}

	@objc private func tabPicked(_ sender: NSSegmentedControl) {
		guard sessions.indices.contains(sender.selectedSegment) else { return }
		select(sender.selectedSegment)
		focus()
	}

	@objc private func addClicked(_ sender: Any?) { newTab() }

	/// View › New Terminal Tab and the strip's + button.
	func newTab() {
		start()
		focus()
	}

	@objc private func closeClicked(_ sender: Any?) {
		guard sessions.indices.contains(current) else { return }
		if sessions[current].command != nil {
			end(sessions[current])
			remove(at: current)
		} else {
			sessions[current].view.terminate()
			// processTerminated removes the tab.
		}
	}

	@objc private func fontChanged(_ note: Notification) {
		for s in sessions { s.view.font = EditorView.editorFont }
	}

	/// Ends the shell (the project closed).
	func stop() {
		sessions.forEach(end)
		sessions = []
	}

	private func fill(with child: NSView) {
		content.subviews.forEach { $0.removeFromSuperview() }
		child.translatesAutoresizingMaskIntoConstraints = false
		content.addSubview(child)
		NSLayoutConstraint.activate([
			child.topAnchor.constraint(equalTo: content.topAnchor),
			child.bottomAnchor.constraint(equalTo: content.bottomAnchor),
			child.leadingAnchor.constraint(equalTo: content.leadingAnchor),
			child.trailingAnchor.constraint(equalTo: content.trailingAnchor),
		])
	}

	private func showPlaceholder(exited: Bool) {
		let title = NSTextField(labelWithString: exited ? Strings.terminal.shellExited : Strings.terminal.notStarted)
		title.font = .systemFont(ofSize: NSFont.systemFontSize + 2, weight: .semibold)
		title.textColor = .secondaryLabelColor
		let text = NSTextField(wrappingLabelWithString: exited
			? Strings.terminal.startShellHint
			: Strings.terminal.restrictedModeInfo)
		text.textColor = .secondaryLabelColor
		text.alignment = .center
		let button = NSButton(title: Strings.terminal.startTerminal, target: self, action: #selector(startClicked(_:)))
		let stack = NSStackView(views: [title, text, button])
		stack.orientation = .vertical
		stack.alignment = .centerX
		stack.spacing = 6
		stack.setCustomSpacing(12, after: text)
		let box = NSView()
		stack.translatesAutoresizingMaskIntoConstraints = false
		box.addSubview(stack)
		NSLayoutConstraint.activate([
			stack.centerXAnchor.constraint(equalTo: box.centerXAnchor),
			stack.centerYAnchor.constraint(equalTo: box.centerYAnchor),
			stack.leadingAnchor.constraint(greaterThanOrEqualTo: box.leadingAnchor, constant: 16),
		])
		fill(with: box)
		placeholder = box
		updateStrip()
	}

	@objc private func startClicked(_ sender: Any?) { newTab() }

	/// The user's login shell from the account database (what Terminal.app uses), else $SHELL.
	static var loginShell: String {
		if let pw = getpwuid(getuid()), let shell = pw.pointee.pw_shell, let path = String(validatingCString: shell),
		   FileManager.default.isExecutableFile(atPath: path) {
			return path
		}
		return ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
	}

	/// The app's environment for the shell, with the terminal type and a UTF-8 locale
	/// (an app opened from the Finder has no LANG, so Czech text would break).
	static func environment(_ base: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
		var env = base
		env["TERM"] = "xterm-256color"
		env["COLORTERM"] = "truecolor"
		if env["LANG"] == nil, env["LC_ALL"] == nil, env["LC_CTYPE"] == nil { env["LANG"] = "en_US.UTF-8" }
		for key in env.keys where key.hasPrefix("MINORIDE_") { env[key] = nil } // the app's own debug switches
		return env.map { "\($0.key)=\($0.value)" }.sorted()
	}
}

extension ProjectTerminal: TerminalViewDelegate {
	func terminal(_ view: TerminalView, titleChanged title: String) {
		guard let i = sessions.firstIndex(where: { $0.view === view }) else { return }
		sessions[i].title = title.isEmpty ? nil : String(title.prefix(40))
		updateStrip()
	}

	func terminal(_ view: TerminalView, exited status: Int32?) {
		guard let i = sessions.firstIndex(where: { $0.view === view }) else { return }
		guard sessions[i].command != nil else { return remove(at: i) }
		// nil: ended by a signal, or not started.
		sessions[i].status = status ?? -1
		updateStrip()
		sessions[i].onEnd?(status ?? -1)
	}
}

/// MinorIDE › Secure Keyboard Entry: while a terminal has the keyboard focus in the active
/// app, other apps cannot read the keys typed (passwords at a shell prompt), as in Terminal.
@MainActor
enum SecureKeyboardEntry {
	private static let key = "SecureKeyboardEntry"
	private static var active = false

	static var isEnabled: Bool {
		get { UserDefaults.standard.bool(forKey: key) }
		set {
			UserDefaults.standard.set(newValue, forKey: key)
			update()
		}
	}

	/// Turns the system's secure input on or off to match (calls are counted, so balanced).
	static func update() {
		let wanted = isEnabled && NSApp.isActive && NSApp.keyWindow?.firstResponder is TerminalView
		guard wanted != active else { return }
		active = wanted
		if wanted { EnableSecureEventInput() } else { DisableSecureEventInput() }
	}

	/// Follows activation, key window and focus: checked after every event the app handles
	/// (a few comparisons).
	static func observe() {
		let center = NotificationCenter.default
		for name in [NSApplication.didUpdateNotification, NSApplication.didResignActiveNotification] {
			center.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { update() } }
		}
	}
}
