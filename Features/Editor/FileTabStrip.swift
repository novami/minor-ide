import AppKit
import MinorUI

extension Notification.Name {
	/// Posted when tabs were added, closed, renamed or edited, so every strip reads them again.
	static let fileTabsDidChange = Notification.Name("MinorIDE.fileTabsDidChange")
}

/// The tabs of a window above its editor, in as many rows as they need. The system's tab bar would
/// shorten and hide names, and each of its tabs is a window with its own copy of everything around the editor.
@MainActor
final class FileTabStrip: NSView, NSMenuDelegate {
	static let rowHeight: CGFloat = 24
	private static let gap: CGFloat = 4
	private weak var owner: WorkspaceWindow?
	private var tabs: [Tab] = []
	private lazy var height = heightAnchor.constraint(equalToConstant: 0)
	private let separator = NSBox()

	override var isFlipped: Bool { true }

	/// Shows the tabs of `window`, nothing while there is only one.
	func attach(to window: WorkspaceWindow) {
		owner = window
		separator.boxType = .separator
		addSubview(separator)
		height.isActive = true
		setAccessibilityElement(true)
		setAccessibilityRole(.tabGroup)
		setAccessibilityLabel(Strings.window.openFiles)
		NotificationCenter.default.addObserver(self, selector: #selector(tabsChanged), name: .fileTabsDidChange, object: nil)
	}

	@objc private func tabsChanged() { reload() }

	func reload() {
		let all = owner?.tabs ?? []
		let shown = all.count > 1 ? all : []
		while tabs.count > shown.count { tabs.removeLast().removeFromSuperview() }
		while tabs.count < shown.count {
			let tab = Tab()
			let menu = NSMenu()
			menu.delegate = self
			tab.menu = menu
			addSubview(tab)
			tabs.append(tab)
		}
		for (tab, file) in zip(tabs, shown) { tab.show(file, selected: file === owner?.current) }
		isHidden = shown.isEmpty
		needsLayout = true
	}

	override func layout() {
		super.layout()
		var origin = NSPoint(x: Self.gap, y: Self.gap)
		for tab in tabs {
			let width = min(tab.width, bounds.width - 2 * Self.gap)
			if origin.x > Self.gap, origin.x + width > bounds.width - Self.gap {
				origin = NSPoint(x: Self.gap, y: origin.y + Self.rowHeight + Self.gap)
			}
			tab.frame = NSRect(x: origin.x, y: origin.y, width: width, height: Self.rowHeight)
			origin.x += width + Self.gap
		}
		let needed = tabs.isEmpty ? 0 : origin.y + Self.rowHeight + Self.gap
		separator.frame = NSRect(x: 0, y: needed - 1, width: bounds.width, height: 1)
		if height.constant != needed { height.constant = needed }
	}

	// MARK: Menu

	func menuNeedsUpdate(_ menu: NSMenu) {
		menu.removeAllItems()
		guard let file = tabs.first(where: { $0.menu === menu })?.file else { return }
		let close = menu.addItem(withTitle: Strings.menu.close, action: #selector(closeTab(_:)), keyEquivalent: "")
		close.target = self
		close.representedObject = file
		let others = menu.addItem(withTitle: Strings.window.closeOtherTabs, action: #selector(closeOthers(_:)), keyEquivalent: "")
		others.target = self
		others.representedObject = file
		menu.addItem(withTitle: Strings.window.closeSavedTabs, action: #selector(closeSaved(_:)), keyEquivalent: "").target = self
		MenuIcons.apply(to: menu)
	}

	@objc private func closeTab(_ sender: NSMenuItem) {
		guard let file = sender.representedObject as? DocumentWindow else { return }
		owner?.close([file])
	}

	/// Closes every tab but the chosen one, which comes to the front.
	@objc private func closeOthers(_ sender: NSMenuItem) {
		guard let owner, let keep = sender.representedObject as? DocumentWindow else { return }
		owner.select(keep)
		owner.close(owner.tabs.filter { $0 !== keep })
	}

	/// Closes every tab without unsaved changes. When that would be all of them, the one in front
	/// stays, so the project does not close with them.
	@objc private func closeSaved(_ sender: Any?) {
		guard let owner else { return }
		var saved = owner.tabs.filter { !$0.isEdited }
		if saved.count == owner.tabs.count { saved.removeAll { $0 === owner.current } }
		owner.close(saved)
	}

	/// One tab: the file's type and name. The type gives way to a dot for unsaved changes and to a
	/// close button under the mouse. A file changed since the last commit has its name in the colour of
	/// the Git section.
	private final class Tab: NSView {
		private let label = NSTextField(labelWithString: "")
		private let button = NSButton()
		private(set) weak var file: DocumentWindow?
		private var selected = false
		private var edited = false
		private var hovered = false
		private var gitKind: GitChange.Kind?

		/// The label, the button and the space around them.
		var width: CGFloat { ceil(label.intrinsicContentSize.width) + 36 }

		init() {
			super.init(frame: .zero)
			wantsLayer = true
			layer?.cornerRadius = 6
			layer?.borderWidth = 1
			label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
			label.lineBreakMode = .byTruncatingMiddle
			button.isBordered = false
			button.title = ""
			button.imagePosition = .imageOnly
			button.target = self
			button.action = #selector(closeClicked(_:))
			for view in [label, button] {
				view.translatesAutoresizingMaskIntoConstraints = false
				addSubview(view)
			}
			NSLayoutConstraint.activate([
				button.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
				button.centerYAnchor.constraint(equalTo: centerYAnchor),
				button.widthAnchor.constraint(equalToConstant: 16),
				button.heightAnchor.constraint(equalToConstant: 14),
				label.leadingAnchor.constraint(equalTo: button.trailingAnchor, constant: 4),
				label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
				label.centerYAnchor.constraint(equalTo: centerYAnchor),
			])
			addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
			                               owner: self))
			setAccessibilityElement(true)
			setAccessibilityRole(.radioButton)
		}

		@available(*, unavailable)
		required init?(coder: NSCoder) { fatalError("not supported") }

		func show(_ file: DocumentWindow, selected: Bool) {
			self.file = file
			self.selected = selected
			edited = file.isEdited
			label.stringValue = file.tabTitle
			gitKind = file.document.text.gitKind
			let state = gitKind.map { GitPanel.look($0).1 }
			toolTip = [file.url?.path, state].compactMap(\.self).joined(separator: "\n")
			setAccessibilityLabel([file.tabTitle, state].compactMap(\.self).joined(separator: ", "))
			setAccessibilityValue(selected)
			update()
		}

		private func update() {
			// The place of the close button shows the file's type, or a dot for unsaved changes.
			let symbol = hovered ? "xmark" : edited ? "circle.fill" : nil
			let type = FileIcon.look(of: file?.url?.lastPathComponent ?? file?.tabTitle ?? "")
			button.image = NSImage.symbol(symbol ?? type.symbol, Strings.menu.close)
			button.symbolConfiguration = .init(pointSize: symbol == nil ? 11 : 9, weight: symbol == nil ? .medium : .semibold)
			button.contentTintColor = symbol == nil ? type.color : .secondaryLabelColor
			label.textColor = gitKind.map { GitPanel.look($0).2 } ?? (selected ? .labelColor : .secondaryLabelColor)
			needsDisplay = true
		}

		override var wantsUpdateLayer: Bool { true }

		override func updateLayer() {
			// Each tab has its own outline, the one in front is filled more.
			let color: NSColor = selected ? .unemphasizedSelectedContentBackgroundColor
				: hovered ? .tertiarySystemFill : .quinarySystemFill
			layer?.backgroundColor = color.cgColor
			layer?.borderColor = (selected ? NSColor.tertiaryLabelColor : .separatorColor).cgColor
		}

		override func mouseEntered(with event: NSEvent) { hovered = true; update() }
		override func mouseExited(with event: NSEvent) { hovered = false; update() }

		override func mouseDown(with event: NSEvent) { select() }

		override func otherMouseDown(with event: NSEvent) {
			guard event.buttonNumber == 2 else { return super.otherMouseDown(with: event) }
			close()
		}

		override func accessibilityPerformPress() -> Bool {
			select()
			return true
		}

		private func select() {
			guard let file else { return }
			file.shell.select(file)
			file.window.makeFirstResponder(file.find.editor)
		}

		@objc private func closeClicked(_ sender: Any?) {
			close()
		}

		private func close() {
			guard let file else { return }
			file.shell.close([file])
		}
	}
}
