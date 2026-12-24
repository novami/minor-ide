import AppKit
import XCTest
@testable import MinorIDE

@MainActor
final class CommitDiffScrollTests: XCTestCase {
	/// The side with short lines goes as far as the one with long ones.
	func testComparisonScrollsSideways() {
		let view = SideBySideView(oldLabel: "a", newLabel: "b")
		view.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
		view.layoutSubtreeIfNeeded()
		view.show(old: "short\nline", new: "short\n" + String(repeating: "wide ", count: 100))
		view.layoutSubtreeIfNeeded()
		let clips = view.subviews.compactMap { ($0 as? NSScrollView)?.contentView }
		XCTAssertEqual(clips.count, 2)
		for (from, to) in [(0, 1), (1, 0)] {
			clips[from].scroll(to: NSPoint(x: 900, y: 0))
			XCTAssertEqual(clips[to].bounds.minX, 900)
			XCTAssertEqual(clips[to].constrainBoundsRect(clips[to].bounds).minX, 900, accuracy: 1)
		}
	}

	/// Scrolling one side takes the other one along to the same lines, also sideways and at the end.
	func testBothSidesScrollTogether() throws {
		let lines = (0..<200).map { "line \($0) " + String(repeating: "x", count: $0 == 5 ? 400 : 20) }
		let added = (0..<30).map { "added \($0)" }
		var longer = lines
		longer.insert(contentsOf: added, at: 50)
		let pairs: [(old: [String], new: [String])] = [(lines, longer), (longer, lines)]
		for (old, new) in pairs {
			let file = FileManager.default.temporaryDirectory.appendingPathComponent("scroll-\(UUID().uuidString).txt")
			defer { try? FileManager.default.removeItem(at: file) }
			let base = Data(old.joined(separator: "\n").utf8), working = Data(new.joined(separator: "\n").utf8)
			try working.write(to: file)
			let view = CommitDiffView(change: GitChange(path: "a.txt", original: nil, kind: .modified, staging: .none, isSubmodule: false), file: file)
			view.frame = NSRect(x: 0, y: 0, width: 900, height: 400)
			view.layoutSubtreeIfNeeded()
			view.show(PartialStage(base: base, index: base, working: working), selectable: true)
			view.layoutSubtreeIfNeeded()
			let scrolls = view.subviews.compactMap { $0 as? NSScrollView }
			let editors = scrolls.compactMap { $0.documentView as? EditorView }
			XCTAssertEqual(editors.count, 2)
			func top(_ i: Int) -> String {
				let rope = editors[i].rope
				return rope.string(in: rope.lineRange(editors[i].line(atY: max(0, scrolls[i].contentView.bounds.minY) + 1)))
			}
			func x(_ i: Int) -> CGFloat { scrolls[i].contentView.bounds.minX + scrolls[i].contentView.contentInsets.left }
			for (from, to) in [(0, 1), (1, 0)] {
				let clip = scrolls[from].contentView
				let end = editors[from].frame.height - clip.bounds.height
				for y in [20 * editors[from].lineHeight, 120 * editors[from].lineHeight, end] {
					clip.scroll(to: NSPoint(x: 150, y: y))
					XCTAssertEqual(top(from), top(to), "\(from) at \(y)")
					XCTAssertEqual(x(from), x(to), accuracy: 0.5)
					// The place is one the user can scroll to as well.
					let other = scrolls[to].contentView
					XCTAssertEqual(other.constrainBoundsRect(other.bounds).origin.y, other.bounds.minY, accuracy: 0.5)
					XCTAssertEqual(other.constrainBoundsRect(other.bounds).origin.x, other.bounds.minX, accuracy: 0.5)
				}
			}
			XCTAssertTrue(view.close())
		}
	}
}
