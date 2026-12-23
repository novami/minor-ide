import AppKit
import XCTest
@testable import MinorIDE

@MainActor
final class MainMenuTests: XCTestCase {
	private func items(_ menu: NSMenu) -> [NSMenuItem] {
		menu.items.flatMap { $0.submenu.map(items) ?? [$0] }
	}

	func testNoTwoCommandsShareAShortcut() {
		var seen: [String: String] = [:]
		for item in items(MainMenu.build(target: AppDelegate())) where !item.keyEquivalent.isEmpty && !item.isAlternate {
			let key = item.keyEquivalent + "|" + String(item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask).rawValue)
			if let other = seen[key] { XCTFail("\(item.title) and \(other) share \(key)") }
			seen[key] = item.title
		}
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

	func testControlWithALetterGoesToTheFocusedTerminalBeforeTheMenu() throws {
		let terminal = TerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
		let window = NSWindow(contentRect: terminal.frame, styleMask: [.titled], backing: .buffered, defer: true)
		window.isReleasedWhenClosed = false
		defer { window.close() }
		window.contentView?.addSubview(terminal)
		func press(_ character: String, _ flags: NSEvent.ModifierFlags) throws -> Bool {
			let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
			                                          windowNumber: window.windowNumber, context: nil, characters: character,
			                                          charactersIgnoringModifiers: character, isARepeat: false, keyCode: 2))
			return terminal.performKeyEquivalent(with: event)
		}
		XCTAssertFalse(try press("d", .control), "not focused")
		window.makeFirstResponder(terminal)
		XCTAssertTrue(try press("d", .control))
		XCTAssertFalse(try press("d", .command))
		XCTAssertFalse(try press("r", [.control, .shift]))
	}

	func testOptionsOfTheCommandLineAreNotOpenedAsFiles() {
		XCTAssertEqual(AppDelegate.fileArgument(["a.php"]), "a.php")
		XCTAssertNil(AppDelegate.fileArgument(["-NSTreatUnknownArgumentsAsOpen", "NO"]))
		XCTAssertNil(AppDelegate.fileArgument(["-NSDocumentRevisionsDebugMode", "YES"]))
		XCTAssertNil(AppDelegate.fileArgument([]))
	}
}
