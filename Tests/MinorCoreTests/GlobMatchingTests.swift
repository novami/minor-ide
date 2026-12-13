import XCTest
@testable import MinorIDE

final class GlobMatchingTests: XCTestCase {
	func testPatterns() {
		XCTAssertTrue(Glob("a/**/b").matches("a/b"))
		XCTAssertTrue(Glob("a/**/b").matches("a/x/y/b"))
		XCTAssertFalse(Glob("a/**/b").matches("a/xb"))
		XCTAssertTrue(Glob("a/**").matches("a/x/y"))
		XCTAssertTrue(Glob("*.{js,t{s,sx}}", braces: true).matches("a.tsx"))
		XCTAssertTrue(Glob("v{1..3}", braces: true).matches("v2"))
		XCTAssertTrue(Glob("a{b", braces: true).matches("a{b"))
		XCTAssertTrue(Glob("\\*.?").matches("*.č"))
		XCTAssertTrue(Glob("x", anyDepth: true).matches("a/b/x"))
	}

	func testHostilePatternsFinish() {
		let name = String(repeating: "a", count: 200)
		XCTAssertFalse(Glob(String(repeating: "*a", count: 40) + "*b").matches(name))
		XCTAssertFalse(Glob(String(repeating: "**a", count: 40) + "b").matches(name))
		XCTAssertFalse(Glob(String(repeating: "{a,b}", count: 40), braces: true).matches(name))
	}

	func testBracesAroundAndAfterUnclosedOnes() {
		XCTAssertTrue(Glob("{a{b,c}", braces: true).matches("{ac"))
		XCTAssertTrue(Glob("{a,{b}c}{", braces: true).matches("bc{"))
		// Too costly to expand: refused instead of freezing.
		let pattern = String(repeating: "{a,b}", count: 10) + String(repeating: "{", count: 4000)
		XCTAssertEqual(Glob(pattern, braces: true).alternativeCount, 0)
	}

	func testUnclosedBracketsStayLiteral() {
		XCTAssertTrue(Glob("a[b[c").matches("a[b[c"))
		XCTAssertTrue(Glob("[ab]x[").matches("ax["))
		XCTAssertFalse(Glob(String(repeating: "[", count: 4000)).matches("x"))
	}
}
