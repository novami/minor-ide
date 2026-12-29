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

	/// Without an icon a title would start elsewhere than the others.
	func testEveryCommandOfTheMenuBarHasAnIcon() {
		let menu = MainMenu.build(target: AppDelegate())
		MenuIcons.apply(to: menu)
		func missing(_ menu: NSMenu) -> [String] {
			menu.items.flatMap { item -> [String] in
				guard !item.isSeparatorItem else { return [] }
				// Choices with a checkmark, and what the system adds.
				let isChoice = ["setLineEnding:", "setIndent:", "setTabWidth:"].contains(item.action.map(NSStringFromSelector) ?? "")
				return (item.image == nil && !isChoice ? [item.title] : []) + (item.submenu.map(missing) ?? [])
			}
		}
		XCTAssertEqual(menu.items.compactMap(\.submenu).flatMap(missing), [])
	}

	func testSymbolsExist() {
		for symbol in MenuIcons.symbols.values where symbol != MenuIcons.fetch {
			XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), symbol)
		}
	}
}
