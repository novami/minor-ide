import XCTest
@testable import MinorIDE

final class MergeConflictsTests: XCTestCase {
	func testParsesAndResolvesBothSides() throws {
		let lines = ["a", "<<<<<<< HEAD", "mine", "=======", "theirs", ">>>>>>> other", "b"]
		let segments = try XCTUnwrap(MergeConflicts.parse(lines))
		XCTAssertEqual(segments.count, 3)
		XCTAssertEqual(MergeConflicts.result(segments, [.ours]), ["a", "mine", "b"])
		XCTAssertEqual(MergeConflicts.result(segments, [.theirsThenOurs]), ["a", "theirs", "mine", "b"])
		XCTAssertEqual(MergeConflicts.result(segments, [.unresolved]), ["a", "<<<<<<< HEAD", "mine", "=======", "theirs", ">>>>>>> other", "b"])
	}

	func testDiff3KeepsTheBaseWhileUnresolved() throws {
		let lines = ["<<<<<<< HEAD", "x", "||||||| base", "o", "=======", "y", ">>>>>>> t"]
		let segments = try XCTUnwrap(MergeConflicts.parse(lines))
		XCTAssertEqual(MergeConflicts.result(segments, [.unresolved]), lines)
		XCTAssertEqual(MergeConflicts.result(segments, [.theirs]), ["y"])
	}

	func testUnpairedMarkersAreRejectedAndHeadingsAreText() {
		XCTAssertNil(MergeConflicts.parse(["<<<<<<< HEAD", "x", "=======", "y"]))
		XCTAssertNil(MergeConflicts.parse(["<<<<<<< a", "<<<<<<< b"]))
		XCTAssertEqual(MergeConflicts.parse(["Title", "=======", "text"]), [.text(["Title", "=======", "text"])])
	}
}
