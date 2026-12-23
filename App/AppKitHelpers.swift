import AppKit

/// The string AppKit uses for a function or arrow key (NSF1FunctionKey, NSUpArrowFunctionKey…).
func functionKeyString(_ code: Int) -> String {
	UnicodeScalar(code).map { String(Character($0)) } ?? ""
}

/// Rows of the project and database trees, with larger icons than the other lists because they are browsed all the time.
/// Little is left above and below the content, so neighbouring rows stay close.
enum TreeRow {
	static let height: CGFloat = 24
	static let iconSize: CGFloat = 20
	static let symbolSize: CGFloat = 15
	static var font: NSFont { .systemFont(ofSize: 12) }
	static var boldFont: NSFont { .systemFont(ofSize: 12, weight: .semibold) }
}

extension NSImage {
	/// An SF Symbol, an empty image when the name is unknown to this macOS version.
	static func symbol(_ name: String, _ description: String?) -> NSImage {
		NSImage(systemSymbolName: name, accessibilityDescription: description) ?? NSImage()
	}
}

extension NSMenuItem {
	/// The submenu, or an empty menu for an item without one (menus are built in code, so this is never hit).
	var menuOrEmpty: NSMenu { submenu ?? NSMenu() }
}

extension NSAlert {
	/// Text of several sentences under the message, in an alert as wide as its longest line (within
	/// limits). The informative text of an alert is narrow and breaks every line.
	func setWideText(_ text: String) {
		let label = NSTextField(wrappingLabelWithString: text)
		label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		let width = min(max(ceil(label.attributedStringValue.size().width) + 6, 320), 540)
		label.preferredMaxLayoutWidth = width
		let height = label.sizeThatFits(NSSize(width: width, height: .greatestFiniteMagnitude)).height
		// The message starts a little further right than an accessory view.
		let inset: CGFloat = 4
		label.frame = NSRect(x: inset, y: 0, width: width, height: height)
		let area = NSView(frame: NSRect(x: 0, y: 0, width: width + inset, height: height))
		area.addSubview(label)
		accessoryView = area
	}
}

extension NSTextField {
	/// Scrolls long text sideways. A field made with `init(frame:)` wraps it and shows only one of the lines.
	/// Line breaks of a pasted or edited text turn into spaces unless they are kept.
	func keepOnOneLine(keepingLineBreaks: Bool = false) {
		usesSingleLineMode = !keepingLineBreaks
		cell?.wraps = false
		cell?.isScrollable = true
	}
}

extension NSView {
	/// Whether the mouse is over the visible part of the view.
	var isUnderMouse: Bool {
		guard let window else { return false }
		return visibleRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
	}
}
