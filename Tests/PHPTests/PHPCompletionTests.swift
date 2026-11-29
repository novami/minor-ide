import XCTest
@testable import MinorIDE

final class PHPCompletionTests: XCTestCase {
	private let library = """
	<?php
	namespace Lib;
	function helper() {}
	trait Logs { private function log() {} }
	class Base { private $secret; protected $id; public $name; public static $count; const KIND = 1;
	  public static function make() {} protected function boot() {} public function __construct() {} }
	class Widget {}
	"""

	/// The proposals at `^` in `source`.
	private func proposals(_ source: String) -> PHPProposals {
		var bytes = Array(source.utf8)
		guard let offset = bytes.firstIndex(of: UInt8(ascii: "^")) else { return PHPProposals() }
		bytes.remove(at: offset)
		let index = PHPIndex()
		index.update("lib.php", source: Array(library.utf8))
		index.update("global.php", source: Array("<?php class Widget {} function strlen() {}".utf8))
		return PHPCompletion.proposals(at: offset, source: bytes, path: "main.php", index: index)
	}

	private func labels(_ source: String) -> [String] {
		proposals(source).items.map(\.label)
	}

	func testMembers() {
		let head = "<?php use Lib\\{Base, Logs}; class User extends Base { use Logs; private $own; function run() { "
		XCTAssertEqual(labels(head + "$this->^ } }"), ["boot", "id", "log", "name", "own", "run"])
		XCTAssertEqual(labels(head + "$x = 1;\n$this->na^\n} }"), ["boot", "id", "log", "name", "own", "run"])
		XCTAssertEqual(labels(head + "parent::^ } }"), ["__construct", "boot", "$count", "KIND", "make", "class"])
		XCTAssertEqual(labels("<?php use Lib\\Base; Base::^"), ["$count", "KIND", "make", "class"])
		XCTAssertEqual(labels("<?php use Lib\\Base; Base::$^"), ["$count"])
		XCTAssertEqual(labels("<?php use Lib\\Base; (new Base)->^;"), ["name"])
		XCTAssertEqual(labels("<?php $unknown->^"), [])
		XCTAssertEqual(proposals("<?php use Lib\\Base; Base::ma^()").items.first { $0.label == "make" }?.insertText, "make")
	}

	func testVariables() {
		let source = "<?php $outer = 1; function f($first) { $second = function () { $inner = 1; }; $^ }"
		XCTAssertEqual(labels(source), ["$first", "$second"])
		XCTAssertEqual(labels("<?php $first = 1; function f($fi^) {}"), [])
	}

	func testNamesAndImports() throws {
		let source = "<?php\nnamespace App;\n\nuse Lib\\Widget;\n\nnew Ba^"
		let base = try XCTUnwrap(proposals(source).items.first)
		XCTAssertEqual(base.insertText, "Base")
		XCTAssertEqual(base.importText, "\nuse Lib\\Base;")
		XCTAssertEqual(base.importOffset, source.utf8.count - "\n\nnew Ba^".utf8.count)
		// An imported name needs nothing, a second one of the same name is written in full.
		let widgets = proposals("<?php\nnamespace App;\nuse Lib\\Widget;\nnew Widg^").items
		XCTAssertEqual(widgets.map(\.insertText).sorted(), ["Widget", "\\Widget"])
		XCTAssertEqual(widgets.compactMap(\.importText), [])
		let function = try XCTUnwrap(proposals("<?php\nnamespace App;\nhelp^").items.first)
		XCTAssertEqual(function.insertText, "helper($0)")
		XCTAssertEqual(function.importText, "\n\nuse function Lib\\helper;")
		XCTAssertNil(proposals("<?php\nnamespace App;\nstrle^").items.first?.importText)
		XCTAssertEqual(proposals("<?php use Lib\\X, Bas^").items.first?.insertText, "Lib\\Base")
		XCTAssertEqual(labels("<?php class Bas^ {}"), [])
		XCTAssertEqual(labels("<?php // Bas^"), [])
		XCTAssertNil(proposals("<?= Bas^").items.first?.importText)
		XCTAssertTrue(proposals("<?php retur^").list(in: Rope()).silentWords.contains("return"))
	}

	func testListCarriesImportEdit() {
		let source = "<?php\nnamespace App;\nnew Ba^"
		let list = proposals(source).list(in: Rope(bytes: Array(source.utf8.dropLast())))
		XCTAssertEqual(list.items.first?.additionalTextEdits.first?.newText, "\n\nuse Lib\\Base;")
		XCTAssertEqual(list.items.first?.additionalTextEdits.first?.range.start.line, 1)
	}
}
