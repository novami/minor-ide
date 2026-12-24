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

	func testPagesOfTheManual() {
		let source = """
		<?php
		namespace { function array_map() {} function xdebug_info() {} const E_ALL = 1;
		class Exception { const A = 1; protected $message; function __construct() {} function getMessage() {} function __wakeup() {} }
		class DateTimeImmutable { function format() {} function setTime() {} }
		enum RoundingMode { case HalfEven; static function cases() {} } }
		namespace Random { class Randomizer { function getInt() {} } }
		"""
		let index = PHPIndex()
		index.update("stubs", source: Array(source.utf8))
		let types = index.symbols(in: "stubs")
		var pages: [String: String] = [:]
		for symbol in types.flatMap({ [$0] + $0.members }) {
			pages[symbol.name] = PHPManual.page(of: symbol, among: types)?.absoluteString.replacingOccurrences(of: "https://www.php.net/", with: "")
		}
		XCTAssertEqual(pages, [
			"array_map": "function.array-map", "Exception": "class.exception", "A": "class.exception#exception.constants.a",
			"message": "class.exception#exception.props.message", "__construct": "exception.construct", "getMessage": "exception.getmessage",
			"__wakeup": "class.exception", "DateTimeImmutable": "class.datetimeimmutable", "format": "datetime.format",
			"setTime": "datetimeimmutable.settime", "RoundingMode": "enum.roundingmode", "HalfEven": "enum.roundingmode",
			"cases": "enum.roundingmode", "Random\\Randomizer": "class.random-randomizer", "getInt": "random-randomizer.getint",
		])
		let found = index.declarations(of: "array_map", in: .function)
		let markup = PHPHover.markup(for: found, manual: { PHPManual.page(of: $0.symbol, among: types) }, source: { _ in Array(source.utf8) })
		XCTAssertEqual(markup?.blocks.last, .markdown("[https://www.php.net/function.array-map](https://www.php.net/function.array-map)"))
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
