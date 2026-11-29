import XCTest
@testable import MinorIDE

final class PHPHoverTests: XCTestCase {
	private let source = """
	<?php
	namespace Lib;
	/** The limit. */
	const LIMIT = 10;
	class Base {
		/**
		 * Builds one.
		 *
		 * @param int[] $ids
		 */
		#[Attr([1])]
		public static function make(
			array $ids = [],
		): self {}
		public function __construct(private int $id = 0, $other = null) {}
	}
	"""

	private func blocks(_ name: String, member: String? = nil, in space: PHPIndex.Space = .type) -> [MarkupBlock] {
		let index = PHPIndex()
		index.update("lib.php", source: Array(source.utf8))
		var found = index.declarations(of: name, in: space)
		if let member {
			found = found.flatMap { type in
				type.symbol.members.filter { $0.name == member }.map { PHPIndex.Declaration(path: type.path, symbol: $0) }
			}
		}
		return PHPHover.markup(for: found) { _ in Array(self.source.utf8) }?.blocks ?? []
	}

	func testSignaturesAndComments() {
		XCTAssertEqual(blocks("Lib\\LIMIT", in: .constant),
		               [.plain("Lib"), .code("const LIMIT = 10", language: "php"), .plain("The limit.")])
		XCTAssertEqual(blocks("Lib\\Base"), [.plain("Lib"), .code("class Base", language: "php")])
		XCTAssertEqual(blocks("Lib\\Base", member: "make"), [
			.code("public static function make(\n\tarray $ids = [],\n): self", language: "php"),
			.plain("Builds one.\n\n@param int[] $ids"),
		])
		XCTAssertEqual(blocks("Lib\\Base", member: "id"), [.code("private int $id = 0", language: "php")])
	}
}
