import XCTest
@testable import MinorIDE

final class PHPDefinitionTests: XCTestCase {
	private let library = """
	<?php
	namespace Lib;
	const LIMIT = 1;
	function helper() {}
	interface Named { const KIND = 'n'; }
	trait Logs { public function log() {} }
	class Base implements Named { protected $id; public static $count; public static function make() {} }
	enum Color { case Red; }
	"""

	/// The names found at `^` in `source`, as `Type.member` or the plain name.
	private func found(_ source: String) -> [String] {
		var bytes = Array(source.utf8)
		guard let offset = bytes.firstIndex(of: UInt8(ascii: "^")) else { return [] }
		bytes.remove(at: offset)
		let index = PHPIndex()
		index.update("lib.php", source: Array(library.utf8))
		index.update("global.php", source: Array("<?php function strlen() {} function helper() {}".utf8))
		let result = PHPDefinition.find(at: offset, source: bytes, path: "main.php", index: index)
		index.update("main.php", source: bytes) // for the owners of members
		return result.map { declaration in
			let owner = index.symbols(in: declaration.path)
				.first { $0.members.contains(declaration.symbol) }.map { $0.name + "." }
			return (owner ?? "") + declaration.symbol.name
		}
	}

	func testNames() {
		let head = "<?php namespace App; use Lib\\{Base, Color as Paint}; use function Lib\\helper; use const Lib\\LIMIT; "
		XCTAssertEqual(found(head + "new Ba^se();"), ["Lib\\Base"])
		XCTAssertEqual(found(head + "function f(?Paint^ $c): int {}"), ["Lib\\Color"])
		XCTAssertEqual(found(head + "$x instanceof Base^;"), ["Lib\\Base"])
		XCTAssertEqual(found(head + "helper^();"), ["Lib\\helper"])
		XCTAssertEqual(found(head + "strlen^('');"), ["strlen"])
		XCTAssertEqual(found(head + "echo LIMIT^;"), ["Lib\\LIMIT"])
		XCTAssertEqual(found("<?php use Lib\\Ba^se;"), ["Lib\\Base"])
		XCTAssertEqual(found("<?php use function Lib\\hel^per;"), ["Lib\\helper"])
		XCTAssertEqual(found("<?php class Own {} new Own^;"), ["Own"])
		XCTAssertEqual(found("<?php f(helper^: 1);"), [])
		XCTAssertEqual(found("<?php $loc^al = 1;"), [])
	}

	func testMembers() {
		let head = "<?php namespace App; use Lib\\{Base, Color, Logs}; class User extends Base { use Logs; public $name; "
		let method = head + "function run() { "
		XCTAssertEqual(found(method + "$this->lo^g(); } }"), ["Lib\\Logs.log"])
		XCTAssertEqual(found(method + "$this->i^d; } }"), ["Lib\\Base.id"])
		XCTAssertEqual(found(method + "$this->na^me; } }"), ["App\\User.name"])
		XCTAssertEqual(found(method + "static::ma^ke(); } }"), ["Lib\\Base.make"])
		XCTAssertEqual(found(method + "parent::$cou^nt; } }"), ["Lib\\Base.count"])
		XCTAssertEqual(found(method + "self::KI^ND; } }"), ["Lib\\Named.KIND"])
		XCTAssertEqual(found(method + "Color::Re^d; } }"), ["Lib\\Color.Red"])
		XCTAssertEqual(found(method + "(new Base())->MA^KE(); } }"), ["Lib\\Base.make"])
		XCTAssertEqual(found(method + "$other->lo^g(); } }"), [])
		XCTAssertEqual(found("<?php new class { function a() {} function b() { $this->a^(); } };"), ["a"])
	}
}
