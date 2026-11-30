import XCTest
@testable import MinorIDE

final class LatteCodeTests: XCTestCase {
	private var index: PHPIndex {
		let index = PHPIndex()
		index.update("app/model.php", source: Array("""
		<?php namespace App;
		class Product { public string $name; public ?Category $category; function price(): int {} private $secret; }
		class Category { public string $title; }
		class Base { /** @var Product[] */ public array $products; }
		class ShowTemplate extends Base { public Product $product; protected $hidden; }
		""".utf8))
		return index
	}

	/// The template and the place of `^` in it.
	private func marked(_ text: String) -> (source: [UInt8], offset: Int) {
		var source = Array(text.utf8)
		let offset = source.firstIndex(of: UInt8(ascii: "^")) ?? 0
		source.remove(at: offset)
		return (source, offset)
	}

	private func proposed(_ text: String) -> [String] {
		let (source, offset) = marked(text)
		return LatteCode.proposals(at: offset, template: source, path: "app/show.latte", index: index).items.map(\.label)
	}

	private func defined(_ text: String) -> [String] {
		let (source, offset) = marked(text)
		return LatteCode.definitions(at: offset, template: source, path: "app/show.latte", index: index).map(\.symbol.name)
	}

	func testTypesAndCompletion() {
		let members = ["category", "name", "price"]
		XCTAssertEqual(proposed("{varType App\\Product $p}<b>{$p->^}</b>"), members)
		XCTAssertEqual(proposed("{templateType App\\ShowTemplate}{$product->category->^}"), ["title"])
		XCTAssertEqual(proposed("{templateType App\\ShowTemplate}\n{$^}"), ["$product", "$products"])
		XCTAssertEqual(proposed("{templateType App\\ShowTemplate}<li n:foreach=\"$products as $item\">{$item->^|upper}</li>"), members)
		XCTAssertEqual(proposed("{var $p = new App\\Product, $q = 1}{if $p->^}{/if}"), members)
		XCTAssertEqual(proposed("{parameters array<int, App\\Product> $all}{foreach $all as $k => $p}{= $p->^}{/foreach}"), members)
		XCTAssertEqual(proposed("{define row, App\\Product|null $p = null}{include x, a: $p->^}{/define}"), members)
		XCTAssertEqual(proposed("{varType App\\Product $p}{default $p = null}<p n:class=\"$a, $p->^ ? 'x'\">"), members)
		// Neither outside PHP nor names of classes.
		XCTAssertEqual(proposed("{varType App\\Product $p}<p>$p->^</p>"), [])
		XCTAssertEqual(proposed("{= new Prod^}"), [])
	}

	func testDefinitions() {
		XCTAssertEqual(defined("{varType App\\Prod^uct $p}"), ["App\\Product"])
		XCTAssertEqual(defined("{templateType App\\Show^Template}"), ["App\\ShowTemplate"])
		XCTAssertEqual(defined("{templateType App\\ShowTemplate}{$product->pri^ce()|upper}"), ["price"])
		XCTAssertEqual(defined("{varType App\\Product $p}<a title=\"{$p->na^me}\">"), ["name"])
		XCTAssertEqual(defined("{$unknown->na^me}"), [])
	}
}
