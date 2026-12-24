import AppKit

/// Texts copied in the editors since the app started. They stay in memory only.
@MainActor
public enum ClipboardHistory {
	static let maxCount = 30, maxSize = 1 << 20
	/// The latest first.
	public private(set) static var texts: [String] = []

	static func add(_ text: String) {
		guard !text.isEmpty, text.utf8.count <= maxSize else { return }
		texts.removeAll { $0 == text }
		texts.insert(text, at: 0)
		if texts.count > maxCount { texts.removeLast(texts.count - maxCount) }
	}

	/// With what another app put on the clipboard, unless it says that it is a password.
	static func current(_ pasteboard: NSPasteboard = .general) -> [String] {
		let hidden = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"].map { NSPasteboard.PasteboardType($0) }
		guard pasteboard.availableType(from: hidden) == nil, let text = pasteboard.string(forType: .string), !text.isEmpty, text != texts.first else { return texts }
		return [text] + texts.filter { $0 != text }
	}

	/// One line for a menu.
	static func title(of text: String) -> String {
		let line = text.split(whereSeparator: \.isNewline).lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? "␣"
		return line.count > 70 ? line.prefix(69) + "…" : line
	}
}

extension EditorView {
	/// Edit › Paste from History (⇧⌘V): a menu of the copied texts at the caret.
	@objc public func pasteFromHistory(_ sender: Any?) {
		let texts = ClipboardHistory.current()
		guard !document.isReadOnly, !texts.isEmpty, let window else { return NSSound.beep() }
		let menu = NSMenu()
		menu.autoenablesItems = false
		for (at, text) in texts.enumerated() {
			let item = NSMenuItem(title: ClipboardHistory.title(of: text), action: #selector(pasteHistoryItem(_:)), keyEquivalent: at < 9 ? String(at + 1) : "")
			item.keyEquivalentModifierMask = []
			item.target = self
			item.representedObject = text
			let lines = text.count { $0 == "\n" } + 1
			if lines > 1 { item.badge = NSMenuItemBadge(string: String(lines)) }
			item.toolTip = String(text.prefix(1000))
			menu.addItem(item)
		}
		let screen = firstRect(forCharacterRange: NSRange(location: rope.utf16Offset(ofByte: caret), length: 0), actualRange: nil)
		let rect = convert(window.convertFromScreen(screen), from: nil)
		menu.popUp(positioning: nil, at: NSPoint(x: rect.minX, y: rect.maxY), in: self)
	}

	@objc func pasteHistoryItem(_ sender: NSMenuItem) {
		guard let text = sender.representedObject as? String else { return }
		// The clipboard takes it too, so ⌘V repeats it.
		NSPasteboard.general.clearContents()
		NSPasteboard.general.setString(text, forType: .string)
		ClipboardHistory.add(text)
		paste(nil)
	}
}
