import XCTest
@testable import MinorIDE

final class PHPIndexTests: XCTestCase {
	private static func symbols(_ source: String) -> [PHPSymbol] {
		PHPSymbolCollector.symbols(in: PHPParser.parse(Array(("<?php " + source).utf8)))
	}

	func testDefineMakesAConstant() {
		let source = "namespace App; define('FOO', 1); if (!\\defined('B\\\\C')) { \\define(\"B\\\\C\", 2); } define($x, 3); define('A' . 'B', 4);"
		let symbols = Self.symbols(source)
		XCTAssertEqual(symbols.map(\.name), ["FOO", "B\\C"])
		XCTAssertEqual(symbols.map(\.kind), [.constant, .constant])
		let bytes = Array(("<?php " + source).utf8)
		XCTAssertEqual(String(decoding: bytes[Int(symbols[0].nameRange.lowerBound)..<Int(symbols[0].nameRange.upperBound)], as: UTF8.self), "FOO")
	}

	func testDeclarationsAndMembers() {
		let symbols = Self.symbols("""
		namespace App;
		const A = 1, B = 2;
		if (true) { function helper() { class Inner {} } }
		final class User {
			use Loggable;
			public const ROLE = 'x';
			private ?int $id = null, $age;
			public function __construct(public readonly string $name, int $skip = 0) {}
			public static function find() { return new class { public function hidden() {} }; }
		}
		enum Color { case Red; }
		""")
		XCTAssertEqual(symbols.map(\.name), ["App\\A", "App\\B", "App\\helper", "App\\Inner", "App\\User", "App\\Color"])
		let user = symbols.first { $0.name == "App\\User" }
		XCTAssertEqual(user?.modifiers, .final)
		XCTAssertEqual(user?.traits, ["App\\Loggable"])
		XCTAssertEqual(user?.members.map(\.name), ["ROLE", "id", "age", "__construct", "name", "find"])
		XCTAssertEqual(user?.members.map(\.kind), [.classConstant, .property, .property, .method, .property, .method])
		XCTAssertEqual(user?.members.last?.modifiers, [.public, .static])
		XCTAssertEqual(symbols.last?.members.map(\.kind), [.enumCase])
	}

	func testNameResolution() {
		let symbols = Self.symbols("""
		namespace A {
			use X\\Base, X\\Other as Alias;
			use Y\\{First, Sub\\Second as Two, function helper};
			use function Z\\Plain;
			class C extends base implements Alias\\Deep, First, Two, \\Root, namespace\\Own, helper, Plain {}
		}
		namespace B { class D extends Base {} }
		""")
		XCTAssertEqual(symbols.first?.extends, ["X\\Base"])
		XCTAssertEqual(symbols.first?.implements,
		               ["X\\Other\\Deep", "Y\\First", "Y\\Sub\\Second", "Root", "A\\Own", "A\\helper", "A\\Plain"])
		XCTAssertEqual(symbols.last?.extends, ["B\\Base"], "imports end with their namespace")
	}

	func testUpdateAndRemove() {
		let index = PHPIndex()
		index.update("src/a.php", source: Array("<?php namespace N; class Foo {} function foo() {} const Max = 1;".utf8))
		index.update("src/b.php", source: Array("<?php namespace n; class FOO {}".utf8))
		XCTAssertEqual(index.declarations(of: "\\n\\foo", in: .type).map(\.path), ["src/a.php", "src/b.php"])
		XCTAssertEqual(index.declarations(of: "N\\FOO", in: .function).map(\.symbol.name), ["N\\foo"])
		XCTAssertEqual(index.declarations(of: "n\\Max", in: .constant).count, 1)
		XCTAssertEqual(index.declarations(of: "N\\MAX", in: .constant), [])

		index.update("src/a.php", source: Array("<?php class Bar {}".utf8))
		XCTAssertEqual(index.declarations(of: "N\\Foo", in: .type).map(\.path), ["src/b.php"])
		XCTAssertEqual(index.symbols(in: "src/a.php").map(\.name), ["Bar"])

		index.remove("src")
		XCTAssertEqual(index.declarations(of: "Bar", in: .type), [])
		XCTAssertEqual(index.declarations(of: "N\\Foo", in: .type), [])
	}

	func testBrokenSourceKeepsDeclarations() {
		XCTAssertEqual(Self.symbols("class { } function () {} class A extends { public function }").map(\.name), ["A"])
	}
}
