import XCTest
@testable import MinorIDE

final class PHPTypeHierarchyTests: XCTestCase {
	func testParentsAndDescendantsFollowTheIndex() {
		let index = PHPIndex()
		index.update("a.php", source: Array("<?php namespace N; interface I {} class A implements I {} trait T {}".utf8))
		index.update("b.php", source: Array("<?php namespace N; class B extends A { use T; } class C extends B {}".utf8))

		let b = index.declarations(of: "N\\B", in: .type)[0].symbol
		let up = PHPTypeHierarchy.supertypes(of: b, index: index)
		XCTAssertEqual(up.map(\.name), ["N\\A", "N\\T"])
		XCTAssertEqual(up[0].children.map(\.name), ["N\\I"])

		let down = PHPTypeHierarchy.subtypes(of: "N\\A", index: index)
		XCTAssertEqual(down.map(\.name), ["N\\B"])
		XCTAssertEqual(down[0].children.map(\.name), ["N\\C"])
	}

	func testUnknownParentIsListedWithoutPlaceAndCyclesEnd() {
		let index = PHPIndex()
		index.update("a.php", source: Array("<?php class X extends Missing {} class P extends Q {} class Q extends P {}".utf8))
		let x = index.declarations(of: "X", in: .type)[0].symbol
		let up = PHPTypeHierarchy.supertypes(of: x, index: index)
		XCTAssertEqual(up.map(\.name), ["Missing"])
		XCTAssertNil(up[0].path)
		XCTAssertEqual(PHPTypeHierarchy.subtypes(of: "P", index: index).map(\.name), ["Q"])
	}

	func testEnclosingTypeAtTheCaret() {
		let source = Array("<?php class A { function f() { return 1; } }".utf8)
		XCTAssertEqual(PHPTypeHierarchy.enclosingTypes(at: 35, source: source).map(\.name), ["A"])
	}
}
