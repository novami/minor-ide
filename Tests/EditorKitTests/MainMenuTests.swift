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

	func testOptionsOfTheCommandLineAreNotOpenedAsFiles() {
		XCTAssertEqual(AppDelegate.fileArgument(["a.php"]), "a.php")
		XCTAssertNil(AppDelegate.fileArgument(["-NSTreatUnknownArgumentsAsOpen", "NO"]))
		XCTAssertNil(AppDelegate.fileArgument(["-NSDocumentRevisionsDebugMode", "YES"]))
		XCTAssertNil(AppDelegate.fileArgument([]))
	}
}
