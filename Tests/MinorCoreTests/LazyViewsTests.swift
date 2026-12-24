import AppKit
import XCTest
@testable import MinorIDE

@MainActor
final class LazyViewsTests: XCTestCase {
	func testPanelBuildsOnlyTheSelectedSection() {
		let section = PanelView.Section(title: "A", symbol: "terminal", emptyTitle: "", emptyText: "")
		let panel = PanelView(sections: [section, section], label: "Panel", defaultsKey: "LazyViewsTestsSection")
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

	func testGroupedSectionsShareASegmentAndTheTitlesWrap() throws {
		func section(_ title: String, group: Int? = nil) -> PanelView.Section {
			PanelView.Section(title: title, symbol: "terminal", emptyTitle: "", emptyText: "", group: group)
		}
		let panel = PanelView(sections: [section("Terminal"), section("Problems"), section("Hierarchy"), section("Calls", group: 2),
		                                 section("Git"), section("Docker")],
		                      label: "Panel", defaultsKey: "LazyViewsTestsSection")
		defer { UserDefaults.standard.removeObject(forKey: "LazyViewsTestsSection") }
		func pickers() -> [NSSegmentedControl] {
			panel.subviews.compactMap { $0 as? NSStackView }.flatMap { $0.arrangedSubviews.compactMap { $0 as? NSSegmentedControl } }
		}
		func layOut(width: CGFloat) -> [Int] {
			panel.frame = NSRect(x: 0, y: 0, width: width, height: 200)
			panel.needsLayout = true
			panel.layoutSubtreeIfNeeded()
			return pickers().map(\.segmentCount)
		}
		XCTAssertEqual(layOut(width: 1000), [5, 0])
		let oneRow = try XCTUnwrap(pickers().first).intrinsicContentSize.width
		XCTAssertEqual(layOut(width: oneRow), [4, 1])
		XCTAssertEqual(pickers()[1].label(forSegment: 0), "Docker")
		XCTAssertEqual(pickers()[0].label(forSegment: 0), "Terminal")
		XCTAssertEqual(layOut(width: 100), [5, 0])
		XCTAssertEqual(pickers()[0].label(forSegment: 0), "")
		// Both rows show their titles whole, also after a window that grows and shrinks.
		for width in [oneRow, 1000, oneRow + 1, 1000, oneRow] {
			_ = layOut(width: width)
			for row in pickers() where !row.isHidden {
				XCTAssertGreaterThanOrEqual(row.frame.width, row.intrinsicContentSize.width - 1, "\(width)")
				XCTAssertGreaterThanOrEqual(row.convert(row.bounds, to: panel).minX, 0)
			}
		}
		// The hidden member of a group selects its group's segment.
		panel.select(3)
		XCTAssertEqual(panel.selected, 3)
		XCTAssertEqual(pickers()[0].selectedSegment, 2)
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
