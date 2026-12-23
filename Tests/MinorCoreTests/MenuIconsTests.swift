import AppKit
import XCTest
@testable import MinorIDE

@MainActor
final class MenuIconsTests: XCTestCase {
	func testIconsAreMadeWhenTheMenuIsOpened() {
		let menu = NSMenu(), sub = NSMenu()
		let known = sub.addItem(withTitle: "a", action: NSSelectorFromString("renameSymbol:"), keyEquivalent: "")
		let tagged = sub.addItem(withTitle: "b", action: NSSelectorFromString("showBottomSection:"), keyEquivalent: "")
		tagged.representedObject = MenuIcons.Symbol(name: "gear")
		menu.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = sub
		MenuIcons.applyWhenOpened(menu)
		XCTAssertNil(known.image)
		NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
		XCTAssertNotNil(known.image)
		XCTAssertNotNil(tagged.image)
	}

	func testSymbolsExist() {
		for symbol in MenuIcons.symbols.values where symbol != MenuIcons.fetch {
			XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), symbol)
		}
	}
}
