import AppKit
import XCTest
@testable import MinorIDE

@MainActor
final class KeymapTests: XCTestCase {
	private func items(_ menu: NSMenu) -> [NSMenuItem] {
		menu.items.flatMap { $0.submenu.map(items) ?? [$0] }
	}

	private func build(_ keymap: Keymap) -> [NSMenuItem] {
		let saved = Keymap.current
		defer { Keymap.current = saved }
		Keymap.current = keymap
		return items(MainMenu.build(target: AppDelegate()))
	}

	func testNoTwoCommandsShareAShortcutInEitherKeymap() {
		for keymap in Keymap.allCases {
			var seen: [String: String] = [:]
			for item in build(keymap) where !item.keyEquivalent.isEmpty && !item.isAlternate {
				let key = item.keyEquivalent + "|" + String(item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask).rawValue)
				if let other = seen[key] { XCTFail("\(keymap): \(item.title) and \(other) share \(key)") }
				seen[key] = item.title
			}
		}
	}

	func testPhpStormKeymapMovesItsCommandsAndKeepsTheRest() {
		let standard = build(.standard), phpStorm = build(.phpStorm)
		for action in Keymap.movedActions {
			XCTAssertTrue(phpStorm.contains { $0.action == action }, "\(action) is not in the menu")
		}
		func key(_ action: Selector, in list: [NSMenuItem]) -> String? { list.first { $0.action == action }?.keyEquivalent }
		XCTAssertEqual(key(#selector(EditorView.duplicateLines(_:)), in: standard), "d")
		XCTAssertEqual(key(#selector(DocumentWindow.runFile(_:)), in: phpStorm), "r")
		XCTAssertEqual(phpStorm.first { $0.action == #selector(DocumentWindow.runFile(_:)) }?.keyEquivalentModifierMask, .control)
		// ⌘E is Recent Files now: Use Selection for Find lost its key but stays in the menu.
		XCTAssertEqual(phpStorm.first { $0.action == #selector(DocumentWindow.useSelectionForFind(_:)) }?.keyEquivalent, "")
		XCTAssertEqual(key(#selector(DocumentWindow.formatCode(_:)), in: phpStorm), key(#selector(DocumentWindow.formatCode(_:)), in: standard))
	}

	func testGroupsOfTheMenusAreNotEmpty() {
		@MainActor func check(_ menu: NSMenu) {
			XCTAssertFalse(menu.items.first?.isSeparatorItem == true || menu.items.last?.isSeparatorItem == true, menu.title)
			for (item, next) in zip(menu.items, menu.items.dropFirst()) {
				XCTAssertFalse(item.isSeparatorItem && next.isSeparatorItem, menu.title)
			}
			menu.items.compactMap(\.submenu).filter { !$0.items.isEmpty }.forEach(check)
		}
		check(MainMenu.build(target: AppDelegate()))
	}
}
