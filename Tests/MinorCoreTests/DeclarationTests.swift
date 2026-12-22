import XCTest
@testable import MinorIDE

final class DeclarationTests: XCTestCase {
	func testNames() {
		XCTAssertEqual(Declaration.name(in: "final class UserRepository extends Base"), "UserRepository")
		XCTAssertEqual(Declaration.name(in: "\tpublic function findById(int $id): ?User"), "findById()")
		XCTAssertEqual(Declaration.name(in: "func (s *Server) Close() error {"), "Close()")
		XCTAssertNil(Declaration.name(in: "\t$f = function ($x) {"))
		XCTAssertNil(Declaration.name(in: "if ($classic) {"))
	}
}
