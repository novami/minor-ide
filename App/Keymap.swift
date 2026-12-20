import AppKit

/// Keyboard shortcuts of the main menu. `standard` is what the menus define, `phpStorm` moves the commands
/// that PhpStorm's macOS keymap binds differently. A shortcut of another command that the new one would
/// collide with is dropped, the command stays in the menu and in Find Action.
@MainActor
enum Keymap: String, CaseIterable {
	case standard, phpStorm = "phpstorm"

	/// The chosen keymap (settings.json "keymap").
	static var current = Keymap.standard

	private static let f2 = functionKeyString(NSF2FunctionKey), f7 = functionKeyString(NSF7FunctionKey),
	                   f8 = functionKeyString(NSF8FunctionKey), f12 = functionKeyString(NSF12FunctionKey),
	                   up = functionKeyString(NSUpArrowFunctionKey), down = functionKeyString(NSDownArrowFunctionKey)

	private struct Binding {
		let action: Selector
		let key: String
		let modifiers: NSEvent.ModifierFlags
		init(_ action: Selector, _ key: String, _ modifiers: NSEvent.ModifierFlags) { (self.action, self.key, self.modifiers) = (action, key, modifiers) }
	}

	/// PhpStorm, keymap "macOS" (the commands MinorIDE has).
	private static let phpStormBindings: [Binding] = [
		// Editing
		Binding(#selector(EditorView.duplicateLines(_:)), "d", .command),
		Binding(#selector(EditorView.moveLinesUp(_:)), up, [.option, .shift]),
		Binding(#selector(EditorView.moveLinesDown(_:)), down, [.option, .shift]),
		Binding(#selector(DocumentWindow.showParameterInfo(_:)), "p", .command),
		Binding(#selector(DocumentWindow.showDocumentation(_:)), "j", .control),
		Binding(#selector(DocumentWindow.showFindAndReplace(_:)), "r", .command),
		Binding(#selector(EditorView.fold(_:)), "-", .command),
		Binding(#selector(EditorView.unfold(_:)), "+", .command),
		// Navigation and tool windows
		Binding(#selector(DocumentWindow.showRecentFiles(_:)), "e", .command),
		Binding(#selector(DocumentWindow.navigateBack(_:)), "[", .command),
		Binding(#selector(DocumentWindow.navigateForward(_:)), "]", .command),
		Binding(#selector(NSSplitViewController.toggleSidebar(_:)), "1", .command),
		Binding(#selector(DocumentWindow.showDebugger(_:)), "5", .command),
		Binding(#selector(DocumentWindow.showProblems(_:)), "6", .command),
		Binding(#selector(DocumentWindow.showOutline(_:)), f12, .command),
		Binding(#selector(DocumentWindow.newTerminalTab(_:)), f12, .option),
		// Run and debug
		Binding(#selector(DocumentWindow.runFile(_:)), "r", .control),
		Binding(#selector(DocumentWindow.runAgain(_:)), "r", [.control, .option]),
		Binding(#selector(DocumentWindow.runFileTests(_:)), "r", [.control, .shift]),
		Binding(#selector(DocumentWindow.debugFile(_:)), "d", .control),
		Binding(#selector(DocumentWindow.debugContinue(_:)), "r", [.command, .option]),
		Binding(#selector(DocumentWindow.debugStop(_:)), f2, .command),
		Binding(#selector(EditorView.toggleBreakpoint(_:)), f8, .command),
		Binding(#selector(DocumentWindow.debugStepOver(_:)), f8, []),
		Binding(#selector(DocumentWindow.debugStepInto(_:)), f7, []),
		Binding(#selector(DocumentWindow.debugStepOut(_:)), f8, .shift),
		// Git
		Binding(#selector(DocumentWindow.gitPull(_:)), "t", .command),
		Binding(#selector(DocumentWindow.gitPush(_:)), "k", [.command, .shift]),
	]

	/// Puts this keymap's shortcuts on the items of a freshly built menu bar.
	func apply(to menu: NSMenu) {
		guard self == .phpStorm else { return }
		let bindings = Self.phpStormBindings
		let moved = Set(bindings.map { NSStringFromSelector($0.action) })
		let taken = Set(bindings.map { Self.combination($0.key, $0.modifiers) })
		func walk(_ menu: NSMenu) {
			for item in menu.items {
				if let submenu = item.submenu { walk(submenu) }
				guard let action = item.action else { continue }
				if let binding = bindings.first(where: { $0.action == action }) {
					item.keyEquivalent = binding.key
					item.keyEquivalentModifierMask = binding.modifiers
				} else if !moved.contains(NSStringFromSelector(action)), !item.keyEquivalent.isEmpty,
				          taken.contains(Self.combination(item.keyEquivalent, item.keyEquivalentModifierMask)) {
					item.keyEquivalent = ""
				}
			}
		}
		walk(menu)
	}

	private static func combination(_ key: String, _ modifiers: NSEvent.ModifierFlags) -> String {
		key.lowercased() + "|" + String(modifiers.intersection(.deviceIndependentFlagsMask).rawValue)
	}

	/// Selectors this keymap moves, for the test that they all exist in the menu.
	static var movedActions: [Selector] { phpStormBindings.map(\.action) }
}
