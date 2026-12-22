import XCTest
@testable import MinorIDE

final class ThreeWayMergeTests: XCTestCase {
	private func merge(_ base: String, _ mine: String, _ theirs: String) -> ThreeWayMerge.Result {
		func lines(_ text: String) -> String { text.map(String.init).joined(separator: "\n") }
		var result = ThreeWayMerge.merge(base: lines(base), mine: lines(mine), theirs: lines(theirs))
		result.text = result.text.replacingOccurrences(of: "\n", with: "")
		return result
	}

	func testPutsBothSidesTogether() {
		XCTAssertEqual(merge("abcdefg", "aXcdefg", "abcdeYg"), .init(text: "aXcdeYg", conflicts: []))
		XCTAssertEqual(merge("abcdefg", "acdefg", "abcdefgZ"), .init(text: "acdefgZ", conflicts: []))
		XCTAssertEqual(merge("abcdefg", "Qabcdefg", "abcdeg"), .init(text: "Qabcdeg", conflicts: []))
		XCTAssertEqual(merge("abc", "abc", "aXc"), .init(text: "aXc", conflicts: []))
		// The same change on both sides.
		XCTAssertEqual(merge("abcdef", "aXcdef", "aXcdYf"), .init(text: "aXcdYf", conflicts: []))
	}

	func testKeepsMineWhereBothChanged() {
		XCTAssertEqual(merge("abcde", "aXcde", "aYcdZ"), .init(text: "aXcdZ", conflicts: [1..<2]))
		// Overlapping changes of different size.
		XCTAssertEqual(merge("abcdef", "aXYdef", "abQdef"), .init(text: "aXYdef", conflicts: [1..<3]))
		XCTAssertEqual(merge("abcdef", "abef", "abcXef"), .init(text: "abef", conflicts: [2..<2]))
	}
}
