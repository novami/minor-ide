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
		XCTAssertEqual(proposed("{templateType App\\ShowTemplate}{$product|truncate: $product->category->^}"), ["title"])
		// A tag still being typed.
		XCTAssertEqual(proposed("{varType App\\Product $p}\n{$p->^\n<p>"), members)
		// What `{define}` declares stays inside.
		let define = "{varType App\\Product $p}{define x, App\\Category $p}{$p->title}{/define}"
		XCTAssertEqual(proposed(define + "{$p->^}"), members)
		XCTAssertEqual(proposed("{define x, App\\Category $c}{$c->^}{/define}"), ["title"])
		XCTAssertEqual(proposed("<p>$p->^</p>"), [])
	}

	func testNamesAndFilters() {
		XCTAssertEqual(proposed("{= new Prod^}"), ["Product"])
		XCTAssertEqual(proposed("{varType App\\Cat^}"), ["Category"])
		XCTAssertEqual(proposed("{templateType App\\Show^}"), ["ShowTemplate"])
		XCTAssertTrue(proposed("{$a|trunc^}").contains("truncate"))
		XCTAssertEqual(proposed("<p>Prod^</p>"), [])
		XCTAssertEqual(proposed("{include Prod^}"), [])
		XCTAssertEqual(proposed("{varType App\\Product|Cat^ $p}"), ["Category"])
	}

	func testDefinitions() {
		XCTAssertEqual(defined("{varType App\\Prod^uct $p}"), ["App\\Product"])
		XCTAssertEqual(defined("{templateType App\\Show^Template}"), ["App\\ShowTemplate"])
		XCTAssertEqual(defined("{templateType App\\ShowTemplate}{$product->pri^ce()|upper}"), ["price"])
		XCTAssertEqual(defined("{varType App\\Product $p}<a title=\"{$p->na^me}\">"), ["name"])
		XCTAssertEqual(defined("{$unknown->na^me}"), [])
		XCTAssertEqual(defined("{templateType App\\ShowTemplate}{$prod^uct}"), ["product"])
	}

	func testLocalDefinitions() {
		func place(_ text: String) -> Int? {
			let (source, offset) = marked(text)
			return LatteCode.definitions(at: offset, template: source, path: "app/show.latte", index: index)
				.first.map { Int($0.symbol.nameRange.lowerBound) }
		}
		XCTAssertEqual(place("{var $a = 1}{$^a}"), 5)
		XCTAssertEqual(place("{var $a = 1}{foreach $x as $a}{$a^}{/foreach}"), 27)
		XCTAssertEqual(place("{define d, $a}{/define}{varType int $a}{$^a}"), 36)
		XCTAssertNil(place("{$^a}"))
	}

	func testUsagesAndRename() throws {
		let template = "{templateType App\\ShowTemplate}{$product->name}<a n:href=\"show $product->name\">{$other->name}"
		let model = "<?php namespace App; class Product { public string $name; } class ShowTemplate { public Product $product; }"
		let files = ["app/model.php": Array(model.utf8), "app/show.latte": Array(template.utf8)]
		let index = PHPIndex()
		index.update("app/model.php", source: Array(model.utf8))
		func rename(_ word: String) throws -> PHPRename {
			let offset = try XCTUnwrap(model.range(of: "$" + word)).lowerBound.utf16Offset(in: model) + 1
			return try PHPRename.prepare(at: offset, source: Array(model.utf8), path: "app/model.php", index: index,
			                             files: files.keys.sorted()) { files[$0] }
		}
		let member = try rename("name")
		XCTAssertEqual(member.places["app/show.latte"]?.count, 2)
		XCTAssertEqual(member.uncertain, 1)
		let variable = try rename("product")
		XCTAssertEqual(variable.places["app/show.latte"]?.count, 2)
		XCTAssertThrowsError(try variable.plan(to: "other"))
		let first = try XCTUnwrap(template.range(of: "$product")).lowerBound.utf16Offset(in: template) + 1
		let usages = PHPUsages.find(at: first, source: Array(template.utf8), path: "app/show.latte",
		                            index: index, files: files.keys.sorted()) { files[$0] }
		XCTAssertEqual(usages.map(\.path), ["app/model.php", "app/show.latte", "app/show.latte"])
		// A variable declared anew is only reported.
		let again = files.merging(["app/show.latte": Array((template + "{var $product = 1}").utf8)]) { $1 }
		let offset = try XCTUnwrap(model.range(of: "$product")).lowerBound.utf16Offset(in: model) + 1
		let partial = try PHPRename.prepare(at: offset, source: Array(model.utf8), path: "app/model.php", index: index,
		                                    files: again.keys.sorted()) { again[$0] }
		XCTAssertNil(partial.places["app/show.latte"])
		XCTAssertEqual(partial.uncertain, 3)
	}
}
