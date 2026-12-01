import AppKit
import XCTest
@testable import MinorIDE

@MainActor
final class LazyViewsTests: XCTestCase {
	func testPanelBuildsOnlyTheSelectedSection() {
		let section = PanelView.Section(title: "A", symbol: "terminal", emptyTitle: "", emptyText: "")
		let panel = PanelView(sections: [section, section], label: "Panel", defaultsKey: "LazyViewsTestsSection",
		                      hide: (#selector(NSResponder.cancelOperation(_:)), "chevron.down", "Hide"))
		defer { UserDefaults.standard.removeObject(forKey: "LazyViewsTestsSection") }
		panel.select(0)
		var built = 0
		let view = NSView()
		panel.setContent(at: 1) {
			built += 1
			return view
		}
		XCTAssertEqual(built, 0)
		panel.select(1)
		XCTAssertGreaterThan(built, 0)
		XCTAssertNotNil(view.superview)
	}

	func testFindBarIsBuiltWhenShown() {
		let window = DocumentWindow(text: "needle")
		defer { window.window.close() }
		XCTAssertFalse(window.isFindBarShown)
		window.showFindBar(replace: false)
		XCTAssertTrue(window.isFindBarShown)
		XCTAssertNotNil(window.findBarView.superview)
		window.hideFindBar()
		XCTAssertFalse(window.isFindBarShown)
	}
}
