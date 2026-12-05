import AppKit

/// The find bar floating over the top right corner of a terminal (⌘F), the way system
/// terminals have it, so it takes no room from the output.
final class TerminalFindBar: NSVisualEffectView, NSSearchFieldDelegate {
	let field = NSSearchField()
	private let status = NSTextField(labelWithString: "")
	private let navigation = NSSegmentedControl()
	var onQuery: ((String) -> Void)?
	var onStep: ((_ forward: Bool) -> Void)?
	var onClose: (() -> Void)?

	override init(frame: NSRect) {
		super.init(frame: frame)
		material = .popover
		blendingMode = .withinWindow
		state = .active
		wantsLayer = true
		layer?.cornerRadius = 8
		layer?.borderWidth = 0.5
		layer?.borderColor = NSColor.separatorColor.cgColor

		field.placeholderString = Strings.find.findField
		field.setAccessibilityLabel(Strings.find.findField)
		field.sendsSearchStringImmediately = true
		let preferred = field.widthAnchor.constraint(equalToConstant: 200)
		preferred.priority = .defaultHigh
		preferred.isActive = true
		field.delegate = self
		status.textColor = .secondaryLabelColor
		status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		navigation.segmentCount = 2
		navigation.trackingMode = .momentary
		navigation.controlSize = .small
		for (i, name, label) in [(0, "chevron.left", Strings.find.findPrevious), (1, "chevron.right", Strings.find.findNext)] {
			navigation.setImage(NSImage.symbol(name, label), forSegment: i)
			navigation.setToolTip(label, forSegment: i)
		}
		navigation.target = self
		navigation.action = #selector(navigate(_:))
		let done = NSButton(title: Strings.common.done, target: self, action: #selector(close(_:)))
		done.controlSize = .small
		let stack = NSStackView(views: [field, status, navigation, done])
		stack.spacing = 6
		stack.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
		stack.translatesAutoresizingMaskIntoConstraints = false
		addSubview(stack)
		NSLayoutConstraint.activate([
			stack.leadingAnchor.constraint(equalTo: leadingAnchor),
			stack.trailingAnchor.constraint(equalTo: trailingAnchor),
			stack.topAnchor.constraint(equalTo: topAnchor),
			stack.bottomAnchor.constraint(equalTo: bottomAnchor),
			field.widthAnchor.constraint(greaterThanOrEqualToConstant: 120),
			status.widthAnchor.constraint(greaterThanOrEqualToConstant: 56),
		])
		setAccessibilityRole(.group)
		setAccessibilityLabel(Strings.find.findField)
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }

	/// Shows the number of matches or the place of the current one.
	func show(count: Int, current: Int?, hasQuery: Bool) {
		status.stringValue = !hasQuery ? "" : count == 0 ? Strings.common.notFound
			: current.map { Strings.common.indexOfTotal(index: $0 + 1, total: count) } ?? Strings.find.matchCount(count: count)
	}

	func controlTextDidChange(_ note: Notification) { onQuery?(field.stringValue) }

	func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
		switch selector {
		case #selector(insertNewline(_:)):
			onStep?(!(NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false))
		case #selector(cancelOperation(_:)):
			onClose?()
		default:
			return false
		}
		return true
	}

	@objc private func navigate(_ sender: NSSegmentedControl) { onStep?(sender.selectedSegment == 1) }
	@objc private func close(_ sender: Any?) { onClose?() }
}
