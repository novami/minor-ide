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
			pages[symbol.name] = PHPManual.page(of: symbol, among: types)?.url.absoluteString.replacingOccurrences(of: "https://www.php.net/", with: "")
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
		XCTAssertEqual(markup?.blocks.suffix(2).first, .plain("Applies the callback to the elements of the given arrays"))
		XCTAssertEqual(markup?.blocks.last, .markdown("[https://www.php.net/function.array-map](https://www.php.net/function.array-map)"))
	}

	/// The shipped file is complete, sorted and found by its first and last line.
	func testDescriptionsOfTheManual() throws {
		let file = try XCTUnwrap(Bundle.main.url(forResource: "descriptions", withExtension: "txt", subdirectory: "PHPManual"))
		let text = try String(contentsOf: file, encoding: .utf8)
		let lines = text.split(separator: "\n").map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
		XCTAssertGreaterThan(lines.count, 4000)
		XCTAssertTrue(lines.allSatisfy { $0.count == 2 && !$0[1].isEmpty })
		XCTAssertTrue(zip(lines, lines.dropFirst()).allSatisfy { $0[0].utf8.lexicographicallyPrecedes($1[0].utf8) })
		let found = PHPManualDescriptions(Data(text.utf8))
		XCTAssertEqual(lines.filter { found[$0[0]] != $0[1] }, [])
		for missing in ["", "a", "function", "function.array-ma", "function.array-mapp", "~"] { XCTAssertNil(found[missing], missing) }
		XCTAssertNil(PHPManualDescriptions(Data())["a"])
	}

	/// Completion describes what PHP brings, not a function or class of the project with such a name.
	func testCompletionDescribesBuiltInCode() {
		let index = PHPIndex()
		index.update("/stubs", source: Array("<?php function array_map() {} class Exception { function getMessage() {} }".utf8))
		index.update("own.php", source: Array("<?php function array_mapper() {} class Collator { function compare() {} }".utf8))
		func documentation(_ code: String) -> [String: String] {
			let source = Array(("<?php " + code).utf8)
			let items = PHPCompletion.proposals(at: source.count, source: source, path: "a.php", index: index).items
			return Dictionary(uniqueKeysWithValues: items.map { ($0.label, $0.documentation ?? "") })
		}
		XCTAssertEqual(documentation("array_m"), ["array_map": "Applies the callback to the elements of the given arrays", "array_mapper": ""])
		XCTAssertEqual(documentation("(new Exception)->get"), ["getMessage": "Gets the Exception message"])
		XCTAssertEqual(documentation("(new Collator)->com"), ["compare": ""])
	}

	func testLongSignaturesTakeLines() {
		let index = PHPIndex()
		index.update("a.php", source: Array("""
		<?php
		function long(#[A(1, 2)] ?callable $callback, array $array = [1, 2], string|int ...$other): array {}
		function one(string $aVeryLongNameOfTheOnlyParameter = 'and its long default value'): void {}
		""".utf8))
		func signature(_ name: String) -> MarkupBlock? {
			PHPHover.markup(for: index.declarations(of: name, in: .function)) { _ in
				Array("""
				<?php
				function long(#[A(1, 2)] ?callable $callback, array $array = [1, 2], string|int ...$other): array {}
				function one(string $aVeryLongNameOfTheOnlyParameter = 'and its long default value'): void {}
				""".utf8)
			}?.blocks.first
		}
		XCTAssertEqual(signature("long"), .code("function long(\n\t#[A(1, 2)] ?callable $callback,\n\tarray $array = [1, 2],\n\tstring|int ...$other\n): array",
		                                        language: "php"))
		XCTAssertEqual(signature("one"), .code("function one(string $aVeryLongNameOfTheOnlyParameter = 'and its long default value'): void", language: "php"))
	}

	/// The signature has no opening tag, and lines of tags are coloured by their parts.
	@MainActor
	func testColorsOfADescription() throws {
		let saved = EditorView.codeColors
		defer { EditorView.codeColors = saved }
		EditorView.codeColors = .blueSand // it colours every kind
		let light = try XCTUnwrap(NSAppearance(named: .aqua))
		let markup = Markup(blocks: [.plain("Lib"), .code("function make(int $id): self", language: "php"),
		                             .plain("Makes one.\n@param array<int, string> $names The names."),
		                             .code("function other(): void", language: "php")])
		let text = MarkupText.attributed(markup, codeFont: .monospacedSystemFont(ofSize: 12, weight: .regular), appearance: light)
		func attribute(_ key: NSAttributedString.Key, _ part: String) -> Any? {
			text.attribute(key, at: (text.string as NSString).range(of: part).location, effectiveRange: nil)
		}
		let plain = NSColor.labelColor
		for part in ["function", "make", "$id", "@param", "array<", "string>", "$names"] {
			XCTAssertNotEqual(attribute(.foregroundColor, part) as? NSColor, plain, part)
		}
		for part in ["Makes", "The names"] { XCTAssertEqual(attribute(.foregroundColor, part) as? NSColor, plain, part) }
		XCTAssertEqual((attribute(.font, "make") as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold), true)
		for part in ["function", "Makes"] { XCTAssertEqual((attribute(.paragraphStyle, part) as? NSParagraphStyle)?.paragraphSpacingBefore, 8, part) }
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
