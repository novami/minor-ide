import AppKit

/// The header of an SQL editor: the connection, Run and Stop, and how the last statement ended.
/// The buttons act through the responder chain, like the Database menu.
@MainActor
final class SQLConsoleBar: NSView {
	static let height: CGFloat = 38

	private let query: QueryPanel
	private let connections = NSPopUpButton()
	private let connectButton: NSButton
	private let runButton: NSButton
	private let stopButton: NSButton
	private let historyButton: NSButton
	private let spinner = NSProgressIndicator()
	private let statusIcon = NSImageView()
	private let statusText = NSTextField(labelWithString: "")
	/// The titles in the pop-up, so it is only filled again when they change.
	private var shownTitles: [String] = []

	init(query: QueryPanel) {
		self.query = query
		connectButton = Self.button("bolt.horizontal", Strings.database.connect, Strings.database.connect, nil)
		runButton = Self.button("play.fill", Strings.database.run, Strings.database.runStatement + " (⌘↩)",
		                        #selector(DocumentWindow.runSQLStatement(_:)))
		stopButton = Self.button("stop.fill", Strings.database.stop, Strings.database.stopQuery,
		                         #selector(DocumentWindow.stopSQLQuery(_:)))
		historyButton = Self.button("clock.arrow.circlepath", Strings.database.history, Strings.database.history.withEllipsis,
		                            #selector(DocumentWindow.showSQLHistory(_:)))
		super.init(frame: .zero)
		build()
		query.onChange.append { [weak self] in self?.refresh() }
		refresh()
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }

	/// A button with a symbol and a label, its longer name in the tooltip.
	private static func button(_ symbol: String, _ title: String, _ tip: String, _ action: Selector?) -> NSButton {
		let b = NSButton(title: title, image: NSImage.symbol(symbol, title), target: nil, action: action)
		b.bezelStyle = .texturedRounded
		b.imagePosition = .imageLeading
		b.symbolConfiguration = .init(pointSize: 13, weight: .medium)
		b.toolTip = tip
		b.setAccessibilityLabel(tip)
		return b
	}

	private func build() {
		wantsLayer = true
		connectButton.target = self
		connectButton.action = #selector(connect(_:))
		runButton.contentTintColor = .systemGreen
		stopButton.contentTintColor = .systemRed
		connections.controlSize = .regular
		connections.target = self
		connections.action = #selector(picked(_:))
		connections.setAccessibilityLabel(Strings.database.connection)
		connections.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		let database = NSImageView(image: NSImage.symbol("cylinder.split.1x2", nil))
		database.symbolConfiguration = .init(pointSize: 15, weight: .regular)
		database.contentTintColor = .secondaryLabelColor
		spinner.style = .spinning
		spinner.controlSize = .small
		spinner.isDisplayedWhenStopped = false
		statusIcon.symbolConfiguration = .init(pointSize: 15, weight: .regular)
		statusText.font = .systemFont(ofSize: 12)
		statusText.lineBreakMode = .byTruncatingTail
		statusText.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
		let spacer = NSView()
		spacer.setContentHuggingPriority(.defaultLow - 1, for: .horizontal)
		let separator = NSBox()
		separator.boxType = .separator
		let line = NSBox()
		line.boxType = .separator
		let bar = NSStackView(views: [database, connections, connectButton, separator, runButton, stopButton, historyButton,
		                              spacer, spinner, statusIcon, statusText])
		bar.spacing = 8
		bar.translatesAutoresizingMaskIntoConstraints = false
		line.translatesAutoresizingMaskIntoConstraints = false
		addSubview(bar)
		addSubview(line)
		NSLayoutConstraint.activate([
			heightAnchor.constraint(equalToConstant: Self.height),
			bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
			bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
			bar.centerYAnchor.constraint(equalTo: centerYAnchor),
			connections.widthAnchor.constraint(lessThanOrEqualToConstant: 260),
			separator.heightAnchor.constraint(equalToConstant: 18),
			statusText.widthAnchor.constraint(lessThanOrEqualToConstant: 520),
			line.leadingAnchor.constraint(equalTo: leadingAnchor),
			line.trailingAnchor.constraint(equalTo: trailingAnchor),
			line.bottomAnchor.constraint(equalTo: bottomAnchor),
		])
		setAccessibilityRole(.toolbar)
		setAccessibilityLabel(Strings.database.sqlConsole)
	}

	override func updateLayer() {
		effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor }
	}

	override var wantsUpdateLayer: Bool { true }

	@objc private func picked(_ sender: Any?) {
		let i = connections.indexOfSelectedItem - 1
		guard query.choices.indices.contains(i) else { return }
		query.select(query.choices[i])
		query.connect()
	}

	@objc private func connect(_ sender: Any?) { query.connect() }

	/// Follows the panel: its connections, the choice and how the last statement ended.
	private func refresh() {
		let choices = query.choices
		let titles = choices.map { target in
			target.connection.production ? target.connection.name + " — " + Strings.savedList.production : target.connection.name
		}
		if titles != shownTitles {
			shownTitles = titles
			connections.removeAllItems()
			connections.autoenablesItems = false
			connections.addItem(withTitle: Strings.database.chooseConnection)
			connections.lastItem?.isEnabled = false
			for title in titles { connections.menu?.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: "")) }
		}
		let index = query.chosen.flatMap { c in choices.firstIndex { $0.isSame(c) } }
		connections.selectItem(at: index.map { $0 + 1 } ?? 0)
		let running = query.isRunning
		connections.isEnabled = !running && !choices.isEmpty
		connectButton.isHidden = query.chosen == nil || query.isConnected
		connectButton.isEnabled = !running
		runButton.isEnabled = !running
		stopButton.isEnabled = running
		showOutcome()
	}

	private func showOutcome() {
		spinner.stopAnimation(nil)
		statusIcon.isHidden = false
		func show(_ symbol: String, _ color: NSColor, _ text: String, textColor: NSColor = .labelColor) {
			statusIcon.image = NSImage.symbol(symbol, nil)
			statusIcon.contentTintColor = color
			statusText.stringValue = text
			statusText.textColor = textColor
			statusText.toolTip = text
		}
		switch query.outcome {
		case .idle:
			if query.chosen == nil {
				show("circle.dashed", .secondaryLabelColor, Strings.database.chooseConnection, textColor: .secondaryLabelColor)
			} else if query.isConnected {
				show("bolt.horizontal.circle.fill", .systemGreen, Strings.database.connected, textColor: .secondaryLabelColor)
			} else {
				show("bolt.slash", .secondaryLabelColor, Strings.database.notConnected, textColor: .secondaryLabelColor)
			}
		case .running:
			statusIcon.isHidden = true
			statusText.stringValue = Strings.common.running
			statusText.textColor = .secondaryLabelColor
			statusText.toolTip = nil
			spinner.startAnimation(nil)
		case .connected:
			show("bolt.horizontal.circle.fill", .systemGreen, Strings.database.connected)
		case .done(let summary):
			let text = summary.hasPrefix(Strings.common.done) ? summary : Strings.common.done + " · " + summary
			show("checkmark.circle.fill", .systemGreen, text)
		case .failed(let message):
			show("xmark.octagon.fill", .systemRed, message.replacingOccurrences(of: "\n", with: " "), textColor: .systemRed)
			statusText.toolTip = message
		case .cancelled:
			show("stop.circle.fill", .systemOrange, Strings.database.cancelled, textColor: .secondaryLabelColor)
		}
	}
}
