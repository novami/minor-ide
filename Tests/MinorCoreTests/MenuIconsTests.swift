import AppKit
import XCTest
@testable import MinorIDE

@MainActor
final class MenuIconsTests: XCTestCase {
	func testSymbolsExist() {
		for symbol in MenuIcons.symbols.values {
			XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), symbol)
		}
	}
}
