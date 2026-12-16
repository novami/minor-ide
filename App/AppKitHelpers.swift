import AppKit

/// The string AppKit uses for a function or arrow key (NSF1FunctionKey, NSUpArrowFunctionKey…).
func functionKeyString(_ code: Int) -> String {
	UnicodeScalar(code).map { String(Character($0)) } ?? ""
}

/// Rows of the project and database trees, larger than the other lists because they are browsed all the time.
/// Little is left above and below the content, so neighbouring rows stay close.
enum TreeRow {
	static let height: CGFloat = 26
	static let iconSize: CGFloat = 22
	static let symbolSize: CGFloat = 17
	static var font: NSFont { .systemFont(ofSize: 14) }
	static var boldFont: NSFont { .systemFont(ofSize: 14, weight: .semibold) }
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
