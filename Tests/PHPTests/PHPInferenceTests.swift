import XCTest
@testable import MinorIDE

final class PHPInferenceTests: XCTestCase {
	private let library = """
	<?php
	namespace Lib;
	class Item { public function name(): string {} }
	/**
	 * @property-read Item $first
	 * @method static self create(int $size = 0)
	 * @method Item|null find(string $key)
	 */
	class Box {
		/** @var Item[] */
		public array $items;
		public ?Item $last;
		public function __construct(public readonly Item $main) {}
		/** @return list<Item> */
		public function all(): array {}
		public function copy(): static {}
	}
	class Crate extends Box { public function open() {} }
	enum Size { case Big; public function label() {} }
	/** @return array<string, Item> */
	function items(): array {}
	"""

	/// The members offered at `^`.
	private func members(_ code: String) -> [String] {
		var bytes = Array(("<?php use Lib\\{Box, Crate, Item, Size}; use function Lib\\items; " + code).utf8)
		guard let offset = bytes.firstIndex(of: UInt8(ascii: "^")) else { return [] }
		bytes.remove(at: offset)
		let index = PHPIndex()
		index.update("lib.php", source: Array(library.utf8))
		return PHPCompletion.proposals(at: offset, source: bytes, path: "main.php", index: index).items.map(\.label)
	}

	private let item = ["name"]
	private let box = ["all", "copy", "find", "first", "items", "last", "main"]

	func testDeclaredTypes() {
		XCTAssertEqual(members("function f(?Box $b) { $b->^ }"), box)
		XCTAssertEqual(members("/** @param Item[] $all */ function f(array $all) { $all[0]->^ }"), item)
		XCTAssertEqual(members("function f(Box $b) { $b->last->^ }"), item)
		XCTAssertEqual(members("function f(Box $b) { $b->main->^ }"), item)
		XCTAssertEqual(members("function f(Box $b) { $b->first->^ }"), item)
		XCTAssertEqual(members("function f(Box $b) { $b->find('x')->^ }"), item)
		XCTAssertEqual(members("Box::create()->^"), box)
		XCTAssertEqual(members("(new Crate(new Item))->copy()->^").count, box.count + 1)
		XCTAssertEqual(members("Size::Big->^"), ["label"])
		XCTAssertEqual(members("items()['a']->^"), item)
		XCTAssertEqual(members("function f(Box $b) { $b" + String(repeating: "->copy()", count: 20) + "->^ }"), box)
	}

	func testVariables() {
		XCTAssertEqual(members("$b = new Box(new Item); $c = $b->copy(); $c->^"), box)
		XCTAssertEqual(members("$x = new Box; $x = new Item; $x->^"), item)
		XCTAssertEqual(members("$x = new Item; $x = $x ?? null; $x->^"), item)
		XCTAssertEqual(members("function f(Box $b) { foreach ($b->items as $i) { $i->^ } }"), item)
		XCTAssertEqual(members("function f(Box $b) { foreach ($b->all() as $k => $i) $i->^ }"), item)
		XCTAssertEqual(members("try {} catch (Item $e) { $e->^ }"), item)
		XCTAssertEqual(members("/** @var Item $x */\n$x->^"), item)
		XCTAssertEqual(members("/** @var Item */ $x = make(); $x->^"), item)
		XCTAssertEqual(members("$x = new Item; $f = function () use ($x) { $x->^ };"), item)
		XCTAssertEqual(members("$x = new Item; $f = fn () => $x->^;"), item)
		XCTAssertEqual(members("$x = new Item; function f() { $x->^ }"), [])
		XCTAssertEqual(members("$x->^; $x = new Item;"), [])
	}

	func testDocumentedMember() {
		let index = PHPIndex()
		index.update("lib.php", source: Array(library.utf8))
		let found = index.declarations(of: "Lib\\Box", in: .type).flatMap { type in
			type.symbol.members.filter { $0.name == "find" }.map { PHPIndex.Declaration(path: type.path, symbol: $0) }
		}
		XCTAssertEqual(PHPHover.markup(for: found) { _ in Array(self.library.utf8) }?.blocks,
		               [.code("@method Item|null find(string $key)", language: "php")])
	}
}
