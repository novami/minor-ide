import AppKit
import XCTest
@testable import MinorIDE

/// With scroll bars that are always shown, a column that follows the width of the view must not make them come and go without end,
/// which took a whole processor and gigabytes of memory.
@MainActor
final class SteadyWidthTests: XCTestCase {
	private var root = URL(fileURLWithPath: "/")
	private var seed: UInt64 = 0

	override func setUp() async throws {
		root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		for (folder, count) in [("a", 9), ("b/a longer name of a folder", 4)] {
			let url = root.appendingPathComponent(folder)
			try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
			for i in 0..<count { try Data().write(to: url.appendingPathComponent(String(repeating: "n", count: i * 5) + "\(i).txt")) }
		}
	}

	override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

	private func random(_ n: Int) -> Int {
		seed = seed &* 6364136223846793005 &+ 1442695040888963407
		return Int(seed >> 33) % n
	}

	/// The most changes of the visible part before one drawing, while sizes, rows and open folders change.
	private func worst(_ scroll: NSScrollView, _ outline: NSOutlineView, seed: UInt64, steps: Int, newRows: () -> Void) -> Int {
		self.seed = seed
		scroll.scrollerStyle = .legacy
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
		window.isReleasedWhenClosed = false
		scroll.removeFromSuperview()
		scroll.translatesAutoresizingMaskIntoConstraints = true
		window.contentView?.addSubview(scroll)
		scroll.contentView.postsFrameChangedNotifications = true
		var count = 0, worst = 0
		let observer = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: scroll.contentView, queue: nil) { _ in
			MainActor.assumeIsolated {
				count += 1
				// Ends what would go on.
				if count == 2000 { scroll.autohidesScrollers = false }
			}
		}
		for _ in 0..<steps {
			count = 0
			for _ in 0...random(3) {
				let rows = max(1, outline.numberOfRows)
				switch random(4) {
				case 0: newRows()
				case 1: scroll.setFrameSize(NSSize(width: 100 + random(250), height: 100 + random(300)))
				case 2: scroll.setFrameSize(NSSize(width: scroll.frame.width, height: outline.rect(ofRow: rows - 1).maxY + CGFloat(random(40) - 20)))
				default:
					if let item = outline.item(atRow: random(rows)) { if outline.isItemExpanded(item) { outline.collapseItem(item) } else { outline.expandItem(item) } }
					outline.scrollRowToVisible(random(max(1, outline.numberOfRows)))
				}
			}
			window.displayIfNeeded()
			worst = max(worst, count)
		}
		NotificationCenter.default.removeObserver(observer)
		window.close()
		return worst
	}

	func testGitPanel() {
		let project = Project(root: root, trust: ProjectTrust(storeURL: root.appendingPathComponent("trust.json")))
		for seed in [1, 5, 8] as [UInt64] {
			let panel = GitPanel(project: project)
			XCTAssertLessThan(worst(panel.listScroll, panel.table, seed: seed, steps: 40) {
				let n = 1 + random(24), long = random(40)
				panel.state.changes = (0..<n).map { GitChange(path: ($0 % 3 == 0 ? "dir\($0 % 4)/" : "") + String(repeating: "n", count: $0 == n / 2 ? long : 3) + "\($0).txt", original: nil, kind: .modified, staging: .none, isSubmodule: false) }
				panel.reloadTree(selecting: [])
			}, 30, "\(seed)")
		}
	}

	func testProjectTree() throws {
		let project = Project(root: root, trust: ProjectTrust(storeURL: root.appendingPathComponent("trust.json")))
		for seed in [1, 5, 8] as [UInt64] {
			let tree = ProjectSidebar(project: project), outline = try XCTUnwrap(tree.documentView as? NSOutlineView)
			XCTAssertLessThan(worst(tree, outline, seed: seed, steps: 40) { outline.reloadData() }, 30, "\(seed)")
		}
	}
}
