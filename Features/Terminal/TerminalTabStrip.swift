import AppKit

/// The tabs above the terminal. Each tab shows its close button under the mouse, and the
/// button that opens another tab follows the last one.
@MainActor
final class TerminalTabStrip: NSView {
	/// Of the tabs and the add button, as the tabs of files.
	static let rowHeight = FileTabStrip.rowHeight

	var onSelect: ((Int) -> Void)?
	var onClose: ((Int) -> Void)?
	var onAdd: (() -> Void)?

	private let tabs = NSStackView()
	/// Tabs that do not fit are scrolled to, so none of them shrinks to nothing.
	private let scroll = NSScrollView()
	private var shown: (count: Int, selected: Int) = (0, 0)

	override init(frame: NSRect) {
		super.init(frame: frame)
		tabs.spacing = 2
		tabs.translatesAutoresizingMaskIntoConstraints = false
		scroll.documentView = tabs
		scroll.drawsBackground = false
		scroll.verticalScrollElasticity = .none
		let add = NSButton(image: NSImage.symbol("plus", Strings.menu.newTerminalTab), target: self, action: #selector(addClicked(_:)))
		add.bezelStyle = .rounded
		add.bezelColor = .controlAccentColor
		add.symbolConfiguration = .init(pointSize: 13, weight: .bold)
		add.toolTip = Strings.menu.newTerminalTab
		add.widthAnchor.constraint(equalToConstant: 36).isActive = true
		add.heightAnchor.constraint(equalToConstant: Self.rowHeight).isActive = true
		let row = NSStackView(views: [scroll, add])
		row.spacing = 6
		row.translatesAutoresizingMaskIntoConstraints = false
		addSubview(row)
		// As wide as the tabs while there is room, which keeps the add button after the last one.
		let fit = scroll.widthAnchor.constraint(equalTo: tabs.widthAnchor)
		fit.priority = .defaultLow
		NSLayoutConstraint.activate([
			fit,
			scroll.heightAnchor.constraint(equalToConstant: TerminalTabStrip.rowHeight),
			tabs.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
			tabs.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
			row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
			row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
			row.centerYAnchor.constraint(equalTo: centerYAnchor),
		])
		setAccessibilityElement(true)
		setAccessibilityRole(.tabGroup)
		setAccessibilityLabel(Strings.terminal.tabs)
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }

	/// Keeps the views of the tabs, so a new title does not lose the hover.
	func show(_ titles: [String], selected: Int) {
		var views = tabs.arrangedSubviews.compactMap { $0 as? Tab }
		while views.count > titles.count { views.removeLast().removeFromSuperview() }
		while views.count < titles.count {
			let tab = Tab(index: views.count, strip: self)
			tabs.addArrangedSubview(tab)
			views.append(tab)
		}
		for (i, tab) in views.enumerated() { tab.show(titles[i], selected: i == selected) }
		// A new title must not scroll away from where the user scrolled.
		guard shown != (titles.count, selected), views.indices.contains(selected) else { return }
		shown = (titles.count, selected)
		layoutSubtreeIfNeeded()
		views[selected].scrollToVisible(views[selected].bounds)
	}

	@objc private func addClicked(_ sender: Any?) { onAdd?() }

	private final class Tab: NSView {
		private let index: Int
		private weak var strip: TerminalTabStrip?
		private let title = NSButton(title: "", target: nil, action: nil)
		private let close: NSButton
		private var selected = false

		init(index: Int, strip: TerminalTabStrip) {
			self.index = index
			self.strip = strip
			close = NSButton(image: NSImage.symbol("xmark", Strings.terminal.closeTab), target: nil, action: nil)
			super.init(frame: .zero)
			title.isBordered = false
			title.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
			title.lineBreakMode = .byTruncatingTail
			title.target = self
			title.action = #selector(picked(_:))
			title.setAccessibilityRole(.radioButton)
			// The close button is invisible without the mouse, so VoiceOver gets an action too.
			title.setAccessibilityCustomActions([NSAccessibilityCustomAction(
				name: Strings.terminal.closeTab, target: self, selector: #selector(closeFromAccessibility))])
			close.isBordered = false
			close.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
			close.contentTintColor = .secondaryLabelColor
			close.toolTip = Strings.terminal.closeTab
			close.alphaValue = 0
			close.target = self
			close.action = #selector(closeClicked(_:))
			for v in [title, close] {
				v.translatesAutoresizingMaskIntoConstraints = false
				addSubview(v)
			}
			NSLayoutConstraint.activate([
				heightAnchor.constraint(equalToConstant: TerminalTabStrip.rowHeight),
				title.widthAnchor.constraint(lessThanOrEqualToConstant: 160),
				title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
				title.centerYAnchor.constraint(equalTo: centerYAnchor),
				close.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 4),
				close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
				close.centerYAnchor.constraint(equalTo: centerYAnchor),
				close.widthAnchor.constraint(equalToConstant: 16),
			])
			addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
			                               owner: self))
		}

		@available(*, unavailable)
		required init?(coder: NSCoder) { fatalError("not supported") }

		func show(_ text: String, selected: Bool) {
			title.title = text
			title.toolTip = text
			title.contentTintColor = selected ? .labelColor : .secondaryLabelColor
			title.setAccessibilityValue(selected)
			self.selected = selected
			needsDisplay = true
		}

		override func draw(_ dirtyRect: NSRect) {
			guard selected else { return }
			NSColor.unemphasizedSelectedContentBackgroundColor.setFill()
			NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
		}

		override func updateTrackingAreas() {
			super.updateTrackingAreas()
			// Scrolling and new tabs move views under a still mouse without enter or exit events.
			close.alphaValue = isUnderMouse ? 1 : 0
		}

		override func otherMouseUp(with event: NSEvent) {
			guard event.buttonNumber == 2 else { return super.otherMouseUp(with: event) }
			strip?.onClose?(index)
		}

		override func mouseEntered(with event: NSEvent) { close.alphaValue = 1 }
		override func mouseExited(with event: NSEvent) { close.alphaValue = 0 }

		@objc private func picked(_ sender: Any?) { strip?.onSelect?(index) }
		@objc private func closeClicked(_ sender: Any?) { strip?.onClose?(index) }
		@objc private func closeFromAccessibility() -> Bool {
			strip?.onClose?(index)
			return true
		}
	}
}
