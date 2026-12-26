import AppKit
import XCTest
@testable import MinorIDE

@MainActor
final class ListDetailWindowTests: XCTestCase {
	/// AppKit asks for optional methods by their selector. One a subclass adds is found only when
	/// the name is right, nothing else would tell.
	func testTablesFindTheMethodsOfSubclasses() {
		XCTAssertTrue(GitHistoryWindow.instancesRespond(to: #selector(NSTableViewDelegate.tableView(_:didAdd:forRow:))))
		XCTAssertTrue(LocalHistoryWindow.instancesRespond(to: #selector(NSTableViewDelegate.tableView(_:heightOfRow:))))
		XCTAssertTrue(LocalHistoryWindow.instancesRespond(to: #selector(NSTableViewDelegate.tableView(_:shouldSelectRow:))))
		XCTAssertTrue(ChangedFilesTree.instancesRespond(to: #selector(NSOutlineViewDelegate.outlineViewSelectionDidChange(_:))))
		XCTAssertTrue(FindInFiles.instancesRespond(to: #selector(NSControlTextEditingDelegate.controlTextDidChange(_:))))
		XCTAssertTrue(RebaseWindow.instancesRespond(to: #selector(NSTextDelegate.textDidChange(_:))))
	}
}
