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
	private func members(_ code: String, namespaced: Bool = false) -> [String] {
		let head = namespaced ? "<?php namespace { " + code.replacingOccurrences(of: " namespace {", with: " } namespace {")
			: "<?php use Lib\\{Box, Crate, Item, Size}; use function Lib\\items; " + code
		var bytes = Array(head.utf8)
		guard let offset = bytes.firstIndex(of: UInt8(ascii: "^")) else { return [] }
		bytes.remove(at: offset)
		let index = PHPIndex()
		index.update("lib.php", source: Array(library.utf8))
		index.update("main.php", source: bytes)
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

	func testInstanceofNarrowsTheType() {
		let crate = Set(box + ["open"])
		func narrowed(_ code: String) -> Set<String> { Set(members(code)) }
		XCTAssertEqual(narrowed("function f(Box $b) { if ($b instanceof Crate) { $b->^ } }"), crate)
		XCTAssertEqual(narrowed("function f(Box $b) { if ($b instanceof Crate) {} $b->^ }"), Set(box))
		XCTAssertEqual(narrowed("function f($x) { if ($x instanceof Item && true) { $x->^ } }"), Set(item))
		XCTAssertEqual(narrowed("function f($x) { if ($x instanceof Item || $x instanceof Crate) { $x->^ } }"), Set(item + ["open"] + box))
		XCTAssertEqual(narrowed("function f($x) { return $x instanceof Item ? $x->^ : null; }"), Set(item))
		XCTAssertEqual(narrowed("function f($x) { if ($x instanceof Item) { } else { $x = new Crate; $x->^ } }"), crate)
		XCTAssertEqual(narrowed("function f(Box $b) { if (!($b instanceof Crate)) { return; } $b->^ }"), crate)
		XCTAssertEqual(narrowed("function f(Box $b) { if (!$b instanceof Crate) { throw new \\Exception; } $b->^ }"), crate)
		XCTAssertEqual(narrowed("function f(Box $b) { assert($b instanceof Crate); $b->^ }"), crate)
		XCTAssertEqual(narrowed("function f(Box $b) { if ($b instanceof Crate) { $c = $b; } $c->^ }"), crate)
	}

	func testFlowOfAssignments() {
		let both = Set(box + item)
		func typed(_ code: String) -> Set<String> { Set(members(code)) }
		XCTAssertEqual(typed("$x = new Item; if ($c) { $x = new Box(new Item); } $x->^"), both)
		XCTAssertEqual(typed("if ($c) { $x = new Item; } else { $x = new Box(new Item); } $x->^"), both)
		XCTAssertEqual(typed("$x = new Box(new Item); if ($c) { $x = new Item; $x->^ }"), Set(item))
		XCTAssertEqual(typed("if ($c) { $x = new Box(new Item); } else { $x = new Item; $x->^ }"), Set(item))
		XCTAssertEqual(typed("$x = new Box(new Item); $x = new Item; $x->^"), Set(item))
		XCTAssertEqual(typed("$x = new Item; try { $x = new Box(new Item); } catch (\\Throwable $e) {} $x->^"), both)
		XCTAssertEqual(typed("$x = new Item; foreach ($list as $y) { $x = new Box(new Item); } $x->^"), both)
		XCTAssertEqual(typed("$x = new Item; $c && $x = new Box(new Item); $x->^"), both)
	}

	func testLoopsBringValuesBack() {
		let both = Set(box + item), crate = Set(box + ["open"])
		func typed(_ code: String) -> Set<String> { Set(members(code)) }
		// The next round has what this one leaves.
		XCTAssertEqual(typed("$x = new Item; while ($c) { $x->^; $x = new Box(new Item); }"), both)
		XCTAssertEqual(typed("$x = null; foreach ($l as $y) { if ($x) { $x->^ } $x = new Item; }"), Set(item))
		XCTAssertEqual(typed("$x = new Item; do { $x->^; $x = new Crate; } while ($c);"), Set(crate).union(item))
		XCTAssertEqual(typed("for ($x = new Item; $x->^; $x = new Crate) {}"), crate.union(item))
		XCTAssertEqual(typed("$x = new Item; while ($c) { $x = $x->^; }"), Set(item))
		XCTAssertEqual(typed("function f(Box $b) { while ($c) { $b = $b->last; $b = $b->^; } }"), Set(item))
		XCTAssertEqual(typed("$x = new Item; foreach ($l as $a) { foreach ($m as $b) { $x->^ } $x = new Crate; }"), crate.union(item))
		XCTAssertEqual(typed("foreach ($l as $a) { if ($a) { $x = new Item; } else { $x->^ } }"), Set(item))
		// Not what each round replaces first, what is replaced at its end, or what leaves the loop.
		XCTAssertEqual(typed("while ($c) { $x = new Item; $x->^; $x = new Crate; }"), Set(item))
		XCTAssertEqual(typed("$x = new Item; while ($c) { $x->^; $x = new Crate; $x = new Item; }"), Set(item))
		XCTAssertEqual(typed("$x = new Item; while ($c) { $x->^; if ($d) { $x = new Crate; break; } }"), Set(item))
		XCTAssertEqual(typed("$x = new Item; while ($c) { $x->^; if ($d) { $x = new Crate; continue; } $x = new Item; }"), crate.union(item))
		XCTAssertEqual(typed("$x = new Item; foreach ($x->^ as $x) { $x = new Crate; }"), Set(item))
		XCTAssertEqual(typed("for ($x = new Item, $y = $x->^; $c; ) { $x = new Crate; }"), Set(item))
		// The value of `foreach` replaces what was there.
		XCTAssertEqual(typed("function f(Box $b) { $i = new Crate; foreach ($b->items as $i) { $i->^ } }"), Set(item))
		XCTAssertEqual(typed("function f(Box $b) { $i = new Crate; foreach ($b->items as $i) {} $i->^ }"), crate.union(item))
		// A check in the loop holds in each round, one before it only until the variable changes.
		XCTAssertEqual(typed("$x = new Item; while ($c) { if ($x instanceof Crate) { $x->^ } $x = new Box; }"), crate)
		XCTAssertEqual(typed("function f($x) { if ($x instanceof Crate) { while ($c) { $x->^; $x = new Item; } } }"), crate.union(item))
	}

	func testBranchesThatLeave() {
		let both = Set(box + item)
		func typed(_ code: String) -> Set<String> { Set(members(code)) }
		XCTAssertEqual(typed("$x = new Item; if ($c) { $x = new Box; return; } $x->^"), Set(item))
		XCTAssertEqual(typed("$x = new Item; if ($c) { $x = new Box; throw new E; } $x->^"), Set(item))
		XCTAssertEqual(typed("$x = new Item; foreach ($l as $y) { if ($c) { $x = new Box; break; } } $x->^"), both)
		XCTAssertEqual(typed("$x = new Item; try { if ($c) { $x = new Box; throw new E; } } catch (E $e) { $x->^ }"), both)
		XCTAssertEqual(typed("$x = new Item; switch ($c) { case 1: $x = new Box; break; } $x->^"), both)
		XCTAssertEqual(typed("$x = new Item; switch ($c) { case 1: { $x = new Box; break; } } $x->^"), both)
		XCTAssertEqual(typed("$x = new Item; if ($c) { $x = new Box; return $x->^; }"), Set(box))
	}

	func testManyLoopsStayQuick() {
		// Variables that all follow from each other, in loops in loops.
		let names = (0..<12).map { "$v\($0)" }
		let mixed = names.enumerated().map { "\($1) = $c ? \(names[($0 + 1) % 12])->copy() : \(names[($0 + 5) % 12])->copy();" }.joined(separator: " ")
		let code = "$v0 = new Box; " + String(repeating: "while ($c) { ", count: 8) + mixed + " $v3->^; " + mixed + String(repeating: "}", count: 8)
		let start = Date()
		_ = members(code)
		XCTAssertLessThan(Date().timeIntervalSince(start), 1)
	}

	func testTraitsSeeTheClassesThatUseThem() throws {
		let user = "class U { use T; private Item $made; protected function own(): Box {} }"
		XCTAssertEqual(members("trait T { public int $x; function f() { $this->^ } } " + user), ["f", "made", "own", "x"])
		XCTAssertEqual(members("trait T { function f() { $this->made->^ } } " + user), item)
		XCTAssertEqual(members("trait T { function f() { $this->own()->^ } } " + user), box)
		XCTAssertEqual(members("trait T { function f() { $this->made->^ } } trait M { use T; } class V { use M; public Item $made; }"), item)
		// From outside a trait has only what it declares, and changes of the code do not follow its classes.
		XCTAssertEqual(members("trait T { public int $x; } function f(T $t) { $t->^ } " + user), ["x"])
		let source = Array(("<?php trait T { function f() { $this->made; } } class U { use T; private $made; } class V { use T; private $made; }").utf8)
		let index = PHPIndex(), text = String(decoding: source, as: UTF8.self)
		index.update("main.php", source: source)
		let use = text.utf8.distance(from: text.startIndex, to: text.range(of: "made")!.lowerBound)
		XCTAssertEqual(PHPDefinition.find(at: use, source: source, path: "main.php", index: index).count, 2)
		let declared = text.utf8.distance(from: text.startIndex, to: text.range(of: "$made; }")!.lowerBound) + 1
		let rename = try PHPRename.prepare(at: declared, source: source, path: "main.php", index: index, files: ["main.php"]) { _ in source }
		XCTAssertEqual(rename.places["main.php"]?.count, 1)
	}

	func testValuesOfBuiltInClasses() {
		let library = """
		class SplFileInfo { public function isFile(): bool {} } class DirectoryIterator extends SplFileInfo { public function current(): mixed {} }
		class FilesystemIterator extends DirectoryIterator {} class RecursiveDirectoryIterator extends FilesystemIterator {}
		class RecursiveIteratorIterator { public function current(): mixed {} } class IteratorIterator {}
		class ReflectionProperty { public function getName(): string {} } class ReflectionClass { public function getProperties(): array {} }
		class DOMElement { public function getAttribute(): string {} } class DOMNodeList { public function getIterator(): Iterator {} public function item(int $i) {} }
		class DOMXPath { public function query(string $q): mixed {} }
		"""
		func value(_ code: String) -> [String] { members(code + " namespace { " + library + " }", namespaced: true) }
		XCTAssertEqual(value("foreach (new RecursiveIteratorIterator(new RecursiveDirectoryIterator('.')) as $f) { $f->^ }"), ["isFile"])
		XCTAssertEqual(value("$d = new RecursiveDirectoryIterator('.'); $all = new RecursiveIteratorIterator($d); foreach ($all as $f) { $f->^ }"), ["isFile"])
		XCTAssertEqual(value("foreach (new DirectoryIterator('.') as $f) { $f->^ }"), ["current", "isFile"])
		XCTAssertEqual(value("foreach ((new ReflectionClass('A'))->getProperties() as $p) { $p->^ }"), ["getName"])
		XCTAssertEqual(value("$n = (new DOMXPath)->query('//a'); $n[0]->^"), ["getAttribute"])
		XCTAssertEqual(value("foreach ((new DOMXPath)->query('//a') as $n) { $n->^ }"), ["getAttribute"])
		XCTAssertEqual(value("$n = (new DOMXPath)->query('//a'); $n->item(0)->^"), ["getAttribute"])
		XCTAssertEqual(value("foreach (new IteratorIterator((new ReflectionClass('A'))->getProperties()) as $p) { $p->^ }"), ["getName"])
	}

	func testHostileCodeDoesNotCrashOrGrow() {
		// The value of a `foreach` named like the variable of its subject.
		XCTAssertEqual(members("function f(Box $b) { foreach ($b->^ as $b) {} }"), box)
		// An assignment deeper than any reasonable tree.
		XCTAssertEqual(members("($x = new Item)" + String(repeating: "->a", count: 10_001) + "; $x->^"), item)
		// A class declared twice.
		let twice = "class T { function s(): static {} function go() {} } class T {} $x = new T; $x"
		XCTAssertFalse(members(twice + String(repeating: "->s()", count: 40) + "->^").isEmpty)
	}

	/// Offsets of documented names are those of the file, also when it is not UTF-8.
	func testDocumentedMemberOfAFileThatIsNotUTF8() {
		var source = Array("<?php /** \u{1}\u{1}\n * @property int $size */ class A {}".utf8)
		source = source.map { $0 == 1 ? 0xFF : $0 }
		let index = PHPIndex()
		index.update("a.php", source: source)
		let member = index.declarations(of: "A", in: .type).first?.symbol.members.first
		XCTAssertEqual(member.map { String(decoding: source[Int($0.nameRange.lowerBound)..<Int($0.nameRange.upperBound)], as: UTF8.self) }, "size")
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
