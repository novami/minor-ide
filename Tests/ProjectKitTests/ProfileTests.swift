import XCTest
@testable import MinorIDE

final class ProfileTests: XCTestCase {
	func testGo() throws {
		let raw = """
		PeriodType: cpu nanoseconds
		Period: 10000000
		Samples:
		samples/count cpu/nanoseconds
		         3   30000000: 1 2 2
		         1   10000000: 2
		Locations
		     1: 0x10 M=1 a.inner /p/a.go:12:0 s=10
		             a.(*T).outer /p/a.go:22:0 s=20
		     2: 0x20 M=1 a.main /p/b.go:5:0 s=3
		Mappings
		1: 0x0/0x0/0x0
		"""
		let profile = try XCTUnwrap(Profile.go(raw))
		XCTAssertEqual(profile.duration, 0.04, accuracy: 1e-9)
		let rows = profile.functions.sorted { $0.name < $1.name }
		XCTAssertEqual(rows.map(\.name), ["a.(*T).outer", "a.inner", "a.main"])
		XCTAssertEqual(rows.map { Int(($0.own * 1000).rounded()) }, [0, 30, 10])
		XCTAssertEqual(rows.map { Int(($0.total * 1000).rounded()) }, [30, 30, 40])
		XCTAssertEqual(rows.map(\.line), [20, 10, 3])
		XCTAssertNil(Profile.go("nothing"))
	}

	func testCachegrind() throws {
		let text = """
		version: 1
		creator: xdebug
		events: Time_(10ns) Memory_(bytes)

		fl=(1) php:internal
		fn=(1) php::strlen
		5 100 0

		fl=(2) /p/a.php
		fn=(2) App\\Job->run
		3 200 0
		cfl=(1)
		cfn=(1)
		calls=1 0 0
		4 100 0

		fl=(2)
		fn=(2)
		3 50 0
		cfl=(2)
		cfn=(2)
		calls=1 0 0
		4 300 0

		summary: 350 0
		"""
		let profile = try XCTUnwrap(Profile.cachegrind(Data(text.utf8)))
		let rows = profile.functions.sorted { $0.name < $1.name }
		XCTAssertEqual(rows.map(\.name), ["App\\Job->run", "strlen"])
		XCTAssertEqual(rows.map(\.calls), [2, 1])
		XCTAssertEqual(rows[0].own, 2.5e-6, accuracy: 1e-12)
		XCTAssertEqual(rows[0].total, 3.5e-6, accuracy: 1e-12)
		XCTAssertEqual(rows.map(\.file), ["/p/a.php", nil])
		XCTAssertNil(Profile.cachegrind(Data("x".utf8)))
	}
}
