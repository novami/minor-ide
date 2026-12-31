import AppKit
import MinorUI

/// Xdebug: a section of the bottom panel that checks how Xdebug is set up for the project's PHP (this
/// Mac or its Compose service), tries a connection from PHP to MinorIDE and offers the settings that
/// make PHP connect. Runs PHP, so only in a trusted project.
@MainActor
final class XdebugPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate {
	let view = NSView()
	private let status = NSTextField(labelWithString: "")
	private let table = NSTableView()
	private let settings = NSTextView()
	private let hint = NSTextField(labelWithString: Strings.xdebug.settingsHint)
	private let checkButton = NSButton(title: Strings.xdebug.check, target: nil, action: nil)
	private let verifyButton = NSButton(title: Strings.xdebug.verify, target: nil, action: nil)
	private let copyButton = NSButton(title: Strings.xdebug.copySettings, target: nil, action: nil)
	private unowned let project: Project
	private var checks: [XdebugDoctor.Check] = []
	private var generation = 0
	private(set) var isChecking = false
	private var target: XdebugDoctor.Target?

	init(project: Project) {
		self.project = project
		super.init()
		build()
		status.stringValue = Strings.panel.xdebugEmpty
	}

	func focus() { view.window?.makeFirstResponder(table) }

	/// The port Xdebug connects to: the setting, else Xdebug's default.
	private var port: Int { SettingsFile.load(SettingsFile.userURL)?.xdebugPort ?? 9003 }

	/// Checks the setup, and with `verify` also tries a connection.
	func run(verify: Bool) {
		guard project.isTrusted else { return apply([], message: Strings.xdebug.notTrusted) }
		generation += 1
		let current = generation
		status.stringValue = Strings.xdebug.checking
		isChecking = true
		[checkButton, verifyButton].forEach { $0.isEnabled = false }
		let port = port, listening = project.debugger.isListening
		Task {
			let (login, environment) = await project.toolEnvironment()
			var container: PHPContainer?
			if project.phpService != nil {
				if case .success(let found) = await project.phpContainer(login: login, environment: environment) { container = found }
			}
			guard current == generation, project.isTrusted else { return }
			let php = login.which("php")
			guard container != nil || php != nil else {
				return apply([XdebugDoctor.Check(level: .failure, title: "PHP", detail: Strings.xdebug.phpMissing)], message: "")
			}
			let target = XdebugDoctor.Target(php: php ?? "php", container: container, directory: project.url, environment: environment)
			let found = await Task.detached(priority: .userInitiated) { () -> [XdebugDoctor.Check] in
				var list = XdebugDoctor.checks(for: target, port: port, listeningHere: listening)
				if verify { list.append(XdebugDoctor.verifyConnection(for: target, port: port, listeningHere: listening)) }
				return list
			}.value
			guard current == generation else { return }
			self.target = target
			apply(found, message: "")
			guard verify else { return }
			// The answer to the button is the last one, which a low panel hides.
			table.layoutSubtreeIfNeeded()
			table.scrollRowToVisible(checks.count - 1)
		}
	}

	private func apply(_ list: [XdebugDoctor.Check], message: String) {
		checks = list
		isChecking = false
		table.reloadData()
		status.stringValue = message
		status.isHidden = status.stringValue.isEmpty
		settings.string = XdebugDoctor.settings(for: target, port: port)
		[checkButton, verifyButton].forEach { $0.isEnabled = true }
	}

	@objc private func checkAgain(_ sender: Any?) { run(verify: false) }
	@objc private func verify(_ sender: Any?) { run(verify: true) }
	@objc private func copySettings(_ sender: Any?) {
		NSPasteboard.general.clearContents()
		NSPasteboard.general.setString(settings.string, forType: .string)
	}

	// MARK: Layout

	private func build() {
		let column = NSTableColumn(identifier: .init("check"))
		table.addTableColumn(column)
		table.headerView = nil
		table.style = .plain
		table.backgroundColor = .clear
		table.selectionHighlightStyle = .none
		table.usesAutomaticRowHeights = true
		table.dataSource = self
		table.delegate = self
		table.setAccessibilityLabel(Strings.panel.xdebug)
		let scroll = NSScrollView()
		scroll.documentView = table
		scroll.drawsBackground = false
		scroll.hasVerticalScroller = true
		scroll.autohidesScrollers = true

		status.textColor = .secondaryLabelColor
		status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		hint.textColor = .secondaryLabelColor
		hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		hint.lineBreakMode = .byTruncatingTail
		hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		settings.isEditable = false
		settings.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
		settings.drawsBackground = false
		settings.textContainerInset = NSSize(width: 4, height: 4)
		settings.setAccessibilityLabel(Strings.xdebug.settingsHint)
		let settingsScroll = NSScrollView()
		settingsScroll.documentView = settings
		settingsScroll.drawsBackground = false
		settingsScroll.hasVerticalScroller = true
		settingsScroll.autohidesScrollers = true
		settingsScroll.borderType = .lineBorder
		settings.string = XdebugDoctor.settings(for: nil, port: port)

		for (button, action) in [(checkButton, #selector(checkAgain(_:))), (verifyButton, #selector(verify(_:))),
		                         (copyButton, #selector(copySettings(_:)))] {
			button.target = self
			button.action = action
			button.controlSize = .small
			button.bezelStyle = .rounded
		}
		let buttons = NSStackView(views: [checkButton, verifyButton])
		buttons.spacing = 8
		// A hidden status takes no room in a stack.
		let checks = NSStackView(views: [status, scroll])
		checks.orientation = .vertical
		checks.alignment = .leading
		checks.spacing = 4

		for v in [checks, buttons, hint, settingsScroll, copyButton] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			view.addSubview(v)
		}
		// As in the Git section: a low panel grows, with room for the four checks, one of two lines.
		let room = scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 176)
		room.priority = .defaultHigh
		// The checks on the left, the settings on the right: a wide panel is rather low. The settings are as wide as their longest line.
		let width = settingsScroll.widthAnchor.constraint(equalToConstant: 300)
		width.priority = .defaultHigh
		NSLayoutConstraint.activate([
			room,
			checks.topAnchor.constraint(equalTo: view.topAnchor, constant: 6),
			checks.leadingAnchor.constraint(equalTo: view.leadingAnchor),
			checks.trailingAnchor.constraint(equalTo: settingsScroll.leadingAnchor, constant: -8),
			scroll.widthAnchor.constraint(equalTo: checks.widthAnchor),
			status.leadingAnchor.constraint(equalTo: checks.leadingAnchor, constant: 8),
			buttons.topAnchor.constraint(equalTo: checks.bottomAnchor, constant: 6),
			buttons.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
			buttons.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -8),
			hint.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
			hint.leadingAnchor.constraint(equalTo: settingsScroll.leadingAnchor),
			hint.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -8),
			settingsScroll.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 4),
			width,
			settingsScroll.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.45),
			settingsScroll.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
			settingsScroll.bottomAnchor.constraint(equalTo: copyButton.topAnchor, constant: -6),
			copyButton.leadingAnchor.constraint(equalTo: settingsScroll.leadingAnchor),
			copyButton.bottomAnchor.constraint(equalTo: buttons.bottomAnchor),
		])
	}

	// MARK: Table

	func numberOfRows(in tableView: NSTableView) -> Int { checks.count }

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		let check = checks[row]
		let id = NSUserInterfaceItemIdentifier("XdebugCheck")
		let cell = tableView.makeView(withIdentifier: id, owner: self) as? CheckCell ?? CheckCell()
		cell.identifier = id
		cell.show(check)
		return cell
	}

	/// A check: a coloured mark, its name and what to do about it.
	private final class CheckCell: NSTableCellView {
		private let icon = NSImageView()
		private let title = NSTextField(labelWithString: "")
		private let detail = NSTextField(wrappingLabelWithString: "")

		init() {
			super.init(frame: .zero)
			title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
			detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
			detail.textColor = .secondaryLabelColor
			detail.isSelectable = true
			for v in [icon, title, detail] as [NSView] {
				v.translatesAutoresizingMaskIntoConstraints = false
				addSubview(v)
			}
			NSLayoutConstraint.activate([
				icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
				icon.topAnchor.constraint(equalTo: topAnchor, constant: 5),
				icon.widthAnchor.constraint(equalToConstant: 16),
				title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
				title.topAnchor.constraint(equalTo: topAnchor, constant: 4),
				title.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
				detail.leadingAnchor.constraint(equalTo: title.leadingAnchor),
				detail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
				detail.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),
				detail.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
			])
		}

		required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

		func show(_ check: XdebugDoctor.Check) {
			let (name, color): (String, NSColor) = switch check.level {
			case .ok: ("checkmark.circle.fill", .systemGreen)
			case .warning: ("exclamationmark.triangle.fill", .systemOrange)
			case .failure: ("xmark.octagon.fill", .systemRed)
			}
			icon.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
			icon.contentTintColor = color
			title.stringValue = check.title
			detail.stringValue = check.detail
			setAccessibilityLabel(check.title + ", " + check.detail)
		}
	}
}
