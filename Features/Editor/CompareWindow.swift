import AppKit

/// Two versions of a text, side by side (a unified diff for very large ones). The arrows
/// of the changes appear when `onRevert` is given.
@MainActor
final class CompareWindow: NSObject, NSWindowDelegate {
	/// Above this size (both texts together) the comparison is a unified diff, which is cheaper to build.
	private static let sideBySideLimit = 10 << 20

	let window: NSWindow
	var onClose: (() -> Void)?
	private let view: SideBySideView?
	private let onRevert: ((_ shown: String, _ result: String) -> Bool)?
	private let old: String
	private var new: String

	/// `onRevert` gets the new text as shown and the text with one change put back, and says
	/// whether it took it (not when the text it stands for changed meanwhile).
	init(title: String, old: String, new: String, oldLabel: String, newLabel: String,
	     onRevert: ((_ shown: String, _ result: String) -> Bool)? = nil) {
		self.old = old
		self.new = new
		self.onRevert = onRevert
		window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 700),
		                  styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
		if old.utf8.count + new.utf8.count > Self.sideBySideLimit {
			view = nil
			let scroll = NSTextView.scrollableTextView()
			let text = scroll.documentView as? NSTextView ?? NSTextView()
			text.isEditable = false
			text.textStorage?.setAttributedString(Self.diff(old: old, new: new, oldLabel: oldLabel, newLabel: newLabel))
			text.setAccessibilityLabel(Strings.compare.comparison)
			window.contentView = scroll
			window.subtitle = Strings.compare.comparison
		} else {
			let sideBySide = SideBySideView(oldLabel: oldLabel, newLabel: newLabel)
			sideBySide.canRevert = onRevert != nil
			view = sideBySide
			window.contentView = sideBySide
		}
		window.title = title
		window.isReleasedWhenClosed = false
		super.init()
		if let view {
			view.onRevert = { [weak self] in self?.revert($0) }
			view.show(old: old, new: new)
			window.subtitle = view.blocks.isEmpty ? Strings.compare.versionsIdentical : Strings.compare.comparison
			addChangeButtons()
		}
		window.delegate = self
		window.center()
		window.makeKeyAndOrderFront(nil)
	}

	private func addChangeButtons() {
		func button(_ symbol: String, _ title: String, _ action: Selector) -> NSButton {
			let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: title) ?? NSImage(), target: self, action: action)
			button.bezelStyle = .texturedRounded
			button.toolTip = title
			return button
		}
		let stack = NSStackView(views: [button("chevron.up", Strings.compare.previousChange, #selector(previousChange)),
		                                button("chevron.down", Strings.compare.nextChange, #selector(nextChange))])
		stack.frame.size = stack.fittingSize
		let accessory = NSTitlebarAccessoryViewController()
		accessory.view = stack
		accessory.layoutAttribute = .trailing
		window.addTitlebarAccessoryViewController(accessory)
	}

	@objc private func previousChange() { view?.goToChange(forward: false) }
	@objc private func nextChange() { view?.goToChange(forward: true) }

	private func revert(_ index: Int) {
		guard let view, let onRevert, view.blocks.indices.contains(index) else { return }
		let lines = SideBySide.revert(view.blocks[index], old: view.oldLines, new: view.newLines)
		let result = lines.joined(separator: "\n")
		guard onRevert(new, result) else { return NSSound.beep() }
		new = result
		let origin = view.scrollOrigin
		view.show(old: old, new: result)
		view.scrollOrigin = origin
		window.subtitle = view.blocks.isEmpty ? Strings.compare.versionsIdentical : Strings.compare.comparison
	}

	func windowWillClose(_ notification: Notification) { onClose?() }

	/// Unified line diff, removed lines red and added lines green.
	static func diff(old: String, new: String, oldLabel: String, newLabel: String) -> NSAttributedString {
		let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
		let text = NSMutableAttributedString()
		let lines = LineDiff.unified(old.components(separatedBy: "\n"), new.components(separatedBy: "\n"))
		text.append(NSAttributedString(string: "--- \(oldLabel)\n+++ \(newLabel)\n", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
		if lines.isEmpty {
			text.append(NSAttributedString(string: Strings.compare.versionsIdentical, attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
		}
		for (prefix, line) in lines {
			var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
			switch prefix {
			case "@": attrs[.foregroundColor] = NSColor.secondaryLabelColor
			case "-": attrs[.backgroundColor] = NSColor.systemRed.withAlphaComponent(0.18)
			case "+": attrs[.backgroundColor] = NSColor.systemGreen.withAlphaComponent(0.18)
			default: break
			}
			text.append(NSAttributedString(string: (prefix == "@" ? "" : String(prefix)) + line + "\n", attributes: attrs))
		}
		return text
	}
}
