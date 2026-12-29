import AppKit

/// A sheet over the window with the progress of a command somebody waits for. It closes by itself.
final class ProgressSheet {
	private let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
	private let bar = ProgressBar()
	private let detail = NSTextField(labelWithString: "")
	private let percent = NSTextField(labelWithString: "")
	private let cancelButton = NSButton(title: Strings.common.cancel, target: nil, action: nil)
	private weak var window: NSWindow?
	private let cancel: CancelToken?
	/// Shown, or going to be once it takes long enough.
	private var isWanted = false

	/// Without `cancel` the command cannot be stopped halfway.
	init(_ title: String, over window: NSWindow, cancel: CancelToken? = nil) {
		self.window = window
		self.cancel = cancel
		let label = NSTextField(labelWithString: title)
		label.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
		bar.name = title
		for text in [detail, percent] {
			text.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
			text.textColor = .secondaryLabelColor
		}
		detail.lineBreakMode = .byTruncatingTail
		detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		detail.setContentHuggingPriority(.init(1), for: .horizontal)
		cancelButton.target = self
		cancelButton.action = #selector(cancelClicked(_:))
		cancelButton.keyEquivalent = "\u{1b}"
		let numbers = NSStackView(views: [detail, percent])
		numbers.distribution = .fill
		let buttons = NSStackView(views: [NSView(), cancelButton])
		buttons.isHidden = cancel == nil
		let stack = NSStackView(views: [label, bar, numbers, buttons])
		stack.orientation = .vertical
		stack.alignment = .leading
		stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
		for row in [bar, numbers, buttons] { row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true }
		stack.widthAnchor.constraint(equalToConstant: 460).isActive = true
		panel.contentView = stack
		panel.setContentSize(stack.fittingSize)
	}

	/// A command that is done sooner shows nothing.
	func show(after delay: TimeInterval) {
		isWanted = true
		bar.percent = nil
		guard delay > 0 else { return begin() }
		DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in begin() }
	}

	private func begin() {
		guard isWanted, panel.sheetParent == nil, let window else { return }
		window.beginSheet(panel)
	}

	/// The bar only moves on without a number until the first one comes.
	func update(_ text: String, percent value: Double) {
		guard isWanted else { return }
		bar.percent = value
		percent.stringValue = (value / 100).formatted(.percent.precision(.fractionLength(0)))
		detail.stringValue = text
	}

	/// The full bar stays for a moment, then the sheet closes.
	func finish() {
		guard panel.sheetParent != nil else { return close() }
		update("", percent: 100)
		cancelButton.isEnabled = false
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [self] in close() }
	}

	func close() {
		isWanted = false
		bar.stop()
		if let parent = panel.sheetParent { parent.endSheet(panel) }
	}

	@objc private func cancelClicked(_ sender: Any?) {
		cancelButton.isEnabled = false
		cancel?.cancel()
	}
}

/// A bar that moves without a number until there is one. Two indicators, as one that has moved so keeps moving
/// when it gets a value.
final class ProgressBar: NSStackView {
	private let waiting = NSProgressIndicator(), value = NSProgressIndicator()

	init() {
		super.init(frame: .zero)
		waiting.isIndeterminate = true
		value.isIndeterminate = false
		value.maxValue = 100
		for bar in [waiting, value] {
			bar.style = .bar
			addArrangedSubview(bar)
		}
		value.isHidden = true
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }

	var name = "" {
		didSet { for bar in [waiting, value] { bar.setAccessibilityLabel(name) } }
	}

	var percent: Double? {
		didSet {
			waiting.isHidden = percent != nil
			value.isHidden = percent == nil
			value.doubleValue = percent ?? 0
			if percent == nil { waiting.startAnimation(nil) } else { waiting.stopAnimation(nil) }
		}
	}

	func stop() { waiting.stopAnimation(nil) }
}
