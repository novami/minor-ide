import XCTest
@testable import MinorIDE

final class FileOutlineTests: XCTestCase {
	private func names(_ items: [FileOutline.Item]) -> [String] {
		items.flatMap { [$0.name] + $0.children.map { "  " + $0.name } }
	}

	func testPHPClassWithMembers() throws {
		let source = "<?php namespace App;\nclass A { const X = 1; public $p; function run() {} }\nfunction helper() {}"
		let items = try XCTUnwrap(FileOutline.items(path: "a.php", source: Array(source.utf8)))
		XCTAssertEqual(names(items), ["A", "  X", "  p", "  run", "helper"])
		XCTAssertEqual(String(decoding: Array(source.utf8)[items[0].range], as: UTF8.self), "A")
	}

	func testGoMethodsGroupUnderTheirType() throws {
		let source = "package p\n\ntype S struct{}\n\nfunc (s *S) Run() {}\nfunc Main() {}\nconst (\n\tA = 1\n)\n"
		let items = try XCTUnwrap(FileOutline.items(path: "a.go", source: Array(source.utf8)))
		XCTAssertEqual(names(items), ["S", "  Run", "Main", "A"])
		XCTAssertEqual(String(decoding: Array(source.utf8)[items[0].children[0].range], as: UTF8.self), "Run")
		XCTAssertNil(FileOutline.items(path: "a.txt", source: []))
	}
}
