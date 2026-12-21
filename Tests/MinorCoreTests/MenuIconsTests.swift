import AppKit
import XCTest
@testable import MinorIDE

@MainActor
final class MenuIconsTests: XCTestCase {
	func testSymbolsExist() {
		for symbol in MenuIcons.symbols.values where symbol != MenuIcons.fetch {
			XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), symbol)
		}
	}
}
