import XCTest
@testable import MinorIDE

final class PHPSymbolSearchTests: XCTestCase {
	private func index() -> PHPIndex {
		let index = PHPIndex()
		index.update("app/Model/UserRepository.php", source: Array("""
		<?php namespace App\\Model;
		class UserRepository { public string $table; function findById(int $id) {} const LIMIT = 10; }
		function helper() {}
		""".utf8))
		index.update("/stubs/core.php", source: Array("<?php class UserRepositoryStub {}".utf8))
		return index
	}

	func testFindsTypesAndMembersOfOwnFiles() {
		let found = PHPSymbolSearch.search("userrep", in: index())
		XCTAssertEqual(found.first?.name, "UserRepository")
		XCTAssertEqual(found.first?.container, "App\\Model")
		XCTAssertFalse(found.contains { $0.path.hasPrefix("/") })
		let member = PHPSymbolSearch.search("findby", in: index()).first
		XCTAssertEqual(member?.name, "findById")
		XCTAssertEqual(member?.container, "UserRepository")
		XCTAssertEqual(PHPSymbolSearch.search("table", in: index()).first?.name, "$table")
	}

	func testClassPrefixNarrowsMembers() {
		let found = PHPSymbolSearch.search("UR::lim", in: index())
		XCTAssertEqual(found.map(\.name), ["LIMIT"])
		XCTAssertEqual(PHPSymbolSearch.search("  ", in: index()), [])
	}
}
