#if DEBUG
import AppKit

/// A control of a window as the app describes it to accessibility: those of SwiftUI are no views. Its nodes have the methods of
/// `NSAccessibilityProtocol` without conforming to it, so they are called by name.
@MainActor
struct ClickElement {
	let object: NSObject
	let window: NSWindow

	var role: String { text("accessibilityRole") }
	/// What it is called and what it shows.
	var names: [String] {
		["Label", "Title", "Help", "PlaceholderValue"].map { text("accessibility" + $0) } + [ask("accessibilityValue").map { "\($0)" } ?? ""]
	}
	var isEnabled: Bool {
		typealias Get = @convention(c) (NSObject, Selector) -> Bool
		return call("isAccessibilityEnabled", as: Get.self).map { $0.0(object, $0.1) } ?? true
	}
	/// In the coordinates of the window.
	var frame: NSRect {
		typealias Get = @convention(c) (NSObject, Selector) -> NSRect
		guard let (get, name) = call("accessibilityFrame", as: Get.self) else { return .zero }
		return window.convertFromScreen(get(object, name))
	}
	var center: NSPoint { NSPoint(x: frame.midX, y: frame.midY) }

	/// Presses it as VoiceOver does.
	func press() -> Bool {
		typealias Press = @convention(c) (NSObject, Selector) -> Bool
		return call("accessibilityPerformPress", as: Press.self).map { $0.0(object, $0.1) } ?? false
	}

	/// SwiftUI describes what it shows only once somebody asks for it.
	static func wakeUp() {
		NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true as NSNumber, with: "AXEnhancedUserInterface")
	}

	/// Everything in the window from the top. A SwiftUI view inside AppKit does not tell its parent, so the views are walked too.
	static func all(in window: NSWindow) -> [ClickElement] {
		var seen: Set<ObjectIdentifier> = [], found: [ClickElement] = []
		func walk(_ object: NSObject, _ depth: Int) {
			guard depth < 80, seen.insert(ObjectIdentifier(object)).inserted else { return }
			let element = ClickElement(object: object, window: window)
			found.append(element)
			for child in element.ask("accessibilityChildren") as? [NSObject] ?? [] { walk(child, depth + 1) }
			for child in (object as? NSView)?.subviews ?? [] where !child.isHidden { walk(child, depth + 1) }
		}
		if let frame = window.contentView?.superview { walk(frame, 0) }
		return found.filter { !$0.frame.isEmpty }.sorted { ($1.frame.midY, $0.frame.minX) < ($0.frame.midY, $1.frame.minX) }
	}

	private func text(_ name: String) -> String { ask(name) as? String ?? "" }

	private func ask(_ name: String) -> Any? {
		let selector = NSSelectorFromString(name)
		return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
	}

	private func call<Function>(_ name: String, as type: Function.Type) -> (Function, Selector)? {
		let selector = NSSelectorFromString(name)
		guard object.responds(to: selector), let method = object.method(for: selector) else { return nil }
		return (unsafeBitCast(method, to: type), selector)
	}
}
#endif
