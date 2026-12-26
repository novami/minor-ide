import XCTest
@testable import MinorIDE

final class PHPRenameTests: XCTestCase {
	private struct Result {
		var files: [String: String]
		var moves: [String: String]
		var uncertain: Int
	}

	/// The files after renaming the name at `^` in `main.php` to `new`.
	private func renamed(_ main: String, to new: String, _ others: [String: String] = [:],
	                     outside: [String: String] = [:]) throws -> Result {
		var bytes = Array(main.utf8)
		let offset = try XCTUnwrap(bytes.firstIndex(of: UInt8(ascii: "^")))
		bytes.remove(at: offset)
		var files = others.mapValues { Array($0.utf8) }
		files["main.php"] = bytes
		let all = files.merging(outside.mapValues { Array($0.utf8) }) { own, _ in own }
		let index = PHPIndex()
		for (path, source) in all { index.update(path, source: source) }
		let rename = try PHPRename.prepare(at: offset, source: bytes, path: "main.php", index: index,
		                                   files: Array(files.keys)) { all[$0] }
		let plan = try rename.plan(to: new)
		var texts: [String: String] = [:]
		for (path, ranges) in plan.edits {
			var text = files[path] ?? []
			for range in ranges.reversed() {
				text.replaceSubrange(Int(range.lowerBound)..<Int(range.upperBound), with: Array(plan.name.utf8))
			}
			texts[path] = String(decoding: text, as: UTF8.self)
		}
		return Result(files: texts, moves: plan.moves, uncertain: rename.uncertain)
	}

	private func assertRefused(_ refusal: PHPRename.Refusal, _ main: String, to new: String,
	                           _ others: [String: String] = [:], outside: [String: String] = [:],
	                           line: UInt = #line) {
		XCTAssertThrowsError(try renamed(main, to: new, others, outside: outside), line: line) {
			XCTAssertEqual($0 as? PHPRename.Refusal, refusal, line: line)
		}
	}

	func testClassWithAliasAndFile() throws {
		let result = try renamed("<?php use Lib\\User;\nnew Us^er;", to: "Person", [
			"lib/User.php": "<?php namespace Lib;\nclass User {}",
			"other.php": "<?php use Lib\\User as Account;\nnew Account;",
		])
		XCTAssertEqual(result.files, [
			"main.php": "<?php use Lib\\Person;\nnew Person;",
			"lib/User.php": "<?php namespace Lib;\nclass Person {}",
			"other.php": "<?php use Lib\\Person as Account;\nnew Account;",
		])
		XCTAssertEqual(result.moves, ["lib/User.php": "lib/Person.php"])
	}

	func testMethodAcrossHierarchy() throws {
		let result = try renamed("<?php function f(Child $c, $x) { $c->sa^ve(); $x->save(); }", to: "store", [
			"types.php": """
			<?php interface Saves { function save(); }
			class Base implements Saves { function save() {} }
			class Child extends Base { function save() { parent::save(); } }
			class Other { function save() {} }
			$a = new class implements Saves { function save() {} };
			""",
		])
		XCTAssertEqual(result.files["types.php"], """
		<?php interface Saves { function store(); }
		class Base implements Saves { function store() {} }
		class Child extends Base { function store() { parent::store(); } }
		class Other { function save() {} }
		$a = new class implements Saves { function store() {} };
		""")
		XCTAssertEqual(result.files["main.php"], "<?php function f(Child $c, $x) { $c->store(); $x->save(); }")
		XCTAssertEqual(result.uncertain, 1)
	}

	func testPromotedPropertyAndLocals() throws {
		let main = "<?php class A { function __construct(private $i^d) { echo $id; } function get() { return $this->id; } }"
		XCTAssertEqual(try renamed(main, to: "$key").files["main.php"],
		               "<?php class A { function __construct(private $key) { echo $key; } function get() { return $this->key; } }")
		let local = try renamed("<?php function f($a) { return $^a; }\nf(a: 1); $a = 2;", to: "b")
		XCTAssertEqual(local.files["main.php"], "<?php function f($b) { return $b; }\nf(b: 1); $a = 2;")
		XCTAssertEqual(local.uncertain, 0)
		let text = "<?php $^a = 1; echo \"$a {$a}[0] $a->b\", <<<END\n$a\nEND;"
		XCTAssertEqual(try renamed(text, to: "z").files["main.php"], text.replacingOccurrences(of: "^", with: "")
			.replacingOccurrences(of: "$a", with: "$z"))
	}

	func testPossiblePlacesArePlaces() throws {
		let text = "<?php class A { function save() {} } class B { function save() {} } function f($x, A|B $y) { $x->save(); $y->save(); }", source = Array(text.utf8), index = PHPIndex()
		index.update("a.php", source: source)
		let rename = try PHPRename.prepare(at: 25, source: source, path: "a.php", index: index, files: ["a.php"]) { _ in source }
		XCTAssertEqual(rename.possible.map(\.reason), [.unknownType, .elsewhere])
		XCTAssertEqual(rename.possible.map { String(decoding: source[Int($0.range.lowerBound)..<Int($0.range.upperBound)], as: UTF8.self) }, ["save", "save"])
		XCTAssertEqual(rename.hidden, 0)
	}

	func testRefusals() {
		assertRefused(.outsideProject, "<?php new Th^ing;", to: "Other", outside: ["vendor.php": "<?php class Thing {}"])
		assertRefused(.outsideProject, "<?php class A implements I { function ru^n() {} }", to: "go",
		              outside: ["vendor.php": "<?php interface I { function run(); }"])
		assertRefused(.reserved, "<?php class A { function __constr^uct() {} }", to: "make")
		assertRefused(.invalidName, "<?php class A^ {}", to: "List")
		assertRefused(.taken, "<?php class A^ {} class B {}", to: "b")
		assertRefused(.taken, "<?php class A { function a^() {} } class C extends A { function b() {} }", to: "B")
		assertRefused(.taken, "<?php function f() { $^a = 1; $b = 2; }", to: "b")
		assertRefused(.unknown, "<?php $x->noth^ing();", to: "other")
	}

	/// A trait calls what its class declares. With several classes only a name that means one declaration changes.
	func testMembersUsedByTraits() throws {
		let shared = "<?php trait T { function t() { $this->made->go(); } }", user = "<?php class U { use T; private Item $ma^de; }"
		XCTAssertEqual(try renamed(user, to: "item", ["t.php": shared]).files["t.php"], "<?php trait T { function t() { $this->item->go(); } }")
		let two = try renamed(user, to: "item", ["t.php": shared, "v.php": "<?php class V { use T; private $made; }"])
		XCTAssertNil(two.files["t.php"])
		XCTAssertEqual(two.uncertain, 1)
		// Inherited by one of the classes.
		XCTAssertEqual(try renamed(user, to: "item", ["t.php": shared, "v.php": "<?php class P { protected $made; } class V extends P { use T; }"]).uncertain, 1)
		// From the trait all of them change.
		let all = try renamed("<?php trait T { function t() { $this->ma^de; } }", to: "item", ["u.php": "<?php class U { use T; private $made; }", "v.php": "<?php class V { use T; private $made; }"])
		XCTAssertEqual(all.files, ["main.php": "<?php trait T { function t() { $this->item; } }", "u.php": "<?php class U { use T; private $item; }", "v.php": "<?php class V { use T; private $item; }"])
		XCTAssertEqual(all.uncertain, 0)
	}

	/// The class behind a property differs with the class that uses the trait.
	func testChainsInTraits() throws {
		let shared = "<?php trait T { function t() { $this->made->go(); } }", item = "<?php class Item { function g^o() {} } class U { use T; private Item $made; }"
		XCTAssertEqual(try renamed(item, to: "run", ["t.php": shared]).files["t.php"], "<?php trait T { function t() { $this->made->run(); } }")
		let two = try renamed(item, to: "run", ["t.php": shared, "v.php": "<?php class Other { function go() {} } class V { use T; private Other $made; }"])
		XCTAssertNil(two.files["t.php"])
		XCTAssertEqual(two.uncertain, 1)
		// More classes than are looked at leave it unknown.
		let many = "<?php " + (0..<60).map { "class V\($0) { use T; }" }.joined(separator: " ")
		let result = try renamed(item, to: "run", ["t.php": shared, "v.php": many])
		XCTAssertNil(result.files["t.php"])
		XCTAssertEqual(result.uncertain, 1)
	}

	/// Tags of doc comments name classes and parameters too.
	func testDocComments() throws {
		let main = """
		<?php namespace App; use Lib\\Us^er;
		/** @property User $one User stays. @method User[] all(User $a, int $b)
		 * @throws \\Lib\\User */
		class A {
			/** @var array<int, User|null> */ public $x;
			/** @param Lib\\User $other @param callable(User): User $call
			 * @return User::ONE */
			function f(User $a) {}
		}
		"""
		let result = try renamed(main, to: "Person", ["lib.php": "<?php namespace Lib; /** User. */ class User {}", "other.php": "<?php namespace App; /** @var User $x */ $x = 1;",
		                                             "template.php": "<?php use Lib\\User; /** @template User */ class T { /** @param User $a */ function f($a) {} }"])
		XCTAssertEqual(result.files["main.php"], """
		<?php namespace App; use Lib\\Person;
		/** @property Person $one User stays. @method Person[] all(Person $a, int $b)
		 * @throws \\Lib\\Person */
		class A {
			/** @var array<int, Person|null> */ public $x;
			/** @param Lib\\User $other @param callable(Person): Person $call
			 * @return Person::ONE */
			function f(Person $a) {}
		}
		""")
		XCTAssertEqual(result.files["lib.php"], "<?php namespace Lib; /** User. */ class Person {}")
		XCTAssertNil(result.files["other.php"])
		XCTAssertEqual(result.files["template.php"], "<?php use Lib\\Person; /** @template User */ class T { /** @param User $a */ function f($a) {} }")
		XCTAssertEqual(try renamed("<?php /** @param int $a The $a. @param int $ab */ function f($^a, $ab) {}", to: "b2").files["main.php"],
		               "<?php /** @param int $b2 The $a. @param int $ab */ function f($b2, $ab) {}")
	}

	func testNamedArguments() throws {
		let calls = "<?php new A(id: 1); new B(id: 2); new C(id: 3); $f(id: 4); #[A(id: 5)] class D {} foo(id: 6);"
		let result = try renamed("<?php class A { /** @param int $id */ function __construct(public int $i^d) {} } class B extends A {} class C { function __construct($id) {} } function foo($id) {}",
		                         to: "key", ["calls.php": calls])
		XCTAssertEqual(result.files["main.php"], "<?php class A { /** @param int $key */ function __construct(public int $key) {} } class B extends A {} class C { function __construct($id) {} } function foo($id) {}")
		XCTAssertEqual(result.files["calls.php"], "<?php new A(key: 1); new B(key: 2); new C(id: 3); $f(id: 4); #[A(key: 5)] class D {} foo(id: 6);")
		XCTAssertEqual(result.uncertain, 1)
		let method = try renamed("<?php class A { function go($i^d) {} } class B extends A { function go($id) { return $id; } }", to: "key",
		                         ["calls.php": "<?php function t(A $a, $x) { $a->go(id: 1); $x->go(id: 2); $x->other(id: 3); }"])
		XCTAssertEqual(method.files["calls.php"], "<?php function t(A $a, $x) { $a->go(key: 1); $x->go(id: 2); $x->other(id: 3); }")
		XCTAssertEqual(method.files["main.php"], "<?php class A { function go($key) {} } class B extends A { function go($key) { return $key; } }")
		XCTAssertEqual(method.uncertain, 1)
		XCTAssertEqual(try renamed("<?php $f = fn($i^d) => $id; $f(id: 1);", to: "key").files["main.php"], "<?php $f = fn($key) => $key; $f(key: 1);")
		// Something else may be in the property.
		let kept = try renamed("<?php class A { public $f; function a() { $this->f = fn($i^d) => $id; ($this->f)(id: 1); } }", to: "key")
		XCTAssertEqual(kept.files["main.php"], "<?php class A { public $f; function a() { $this->f = fn($key) => $key; ($this->f)(id: 1); } }")
		XCTAssertEqual(kept.uncertain, 1)
	}

	func testNamedArgumentsOfNEON() throws {
		let code = """
		<?php namespace App;
		class Mail { function __construct(private string $fr^om) {} function other($from) {} }
		class Child extends Mail {}
		class Other { function __construct($from) {} }
		interface MailFactory { function create(): Mail; }
		"""
		let neon = """
		parameters:
			from: App\\Mail(from: 1)
		services:
			- App\\Mail(from: %from%, x: Other(from: 1))
			- App\\Other(from: App\\Child(
				from: 2
			))
			a: App\\Mail(from = 3)
			b:
				create: App\\Mail
				arguments:
					from: 4
				setup:
					- other(from: 5)
			c: {create: App\\Other, arguments: [from: 6]}
			d: {implement: App\\MailFactory, arguments: ['from': 7]}
			-
				type: App\\Mail
				arguments: [from: 8]
			- create: App\\Mail
			  arguments: [from: [from: 9]]
			e: {arguments: [from: 10]}
			f: App\\Unknown(from: 11)
			g: App\\Mail(arguments: [from: 12])
			from: App\\Mail
		"""
		let result = try renamed(code, to: "sender", ["a.neon": neon])
		XCTAssertEqual(result.files["a.neon"], """
		parameters:
			from: App\\Mail(from: 1)
		services:
			- App\\Mail(sender: %from%, x: Other(from: 1))
			- App\\Other(from: App\\Child(
				sender: 2
			))
			a: App\\Mail(sender = 3)
			b:
				create: App\\Mail
				arguments:
					sender: 4
				setup:
					- other(from: 5)
			c: {create: App\\Other, arguments: [from: 6]}
			d: {implement: App\\MailFactory, arguments: ['sender': 7]}
			-
				type: App\\Mail
				arguments: [sender: 8]
			- create: App\\Mail
			  arguments: [sender: [from: 9]]
			e: {arguments: [from: 10]}
			f: App\\Unknown(from: 11)
			g: App\\Mail(arguments: [from: 12])
			from: App\\Mail
		""")
		// In parameters and without a class.
		XCTAssertEqual(result.uncertain, 2)
		// The factory gives its parameter to the one of the same name.
		let factory = "<?php interface F { function create(int $id): A; } interface G { function create(int $id): B; } interface H { function create(): A; }"
		XCTAssertEqual(try renamed("<?php class A { function __construct($i^d) {} } class B { function __construct($id) {} }", to: "key", ["f.php": factory]).uncertain, 1)
	}

	func testNamedArgumentsOfNEONMethods() throws {
		let code = """
		<?php namespace App;
		class Log { function add($te^xt): static {} static function make($text): Log {} }
		class Maker { function log(): Log {} }
		class Other { function add($text) {} }
		"""
		let neon = """
		services:
			maker: App\\Maker
			log:
				create: @maker::log
				setup:
					- add(text: 1)
					- @self::add(text: 2)
					- $x = App\\Other::add(text: 3)
			other: {create: App\\Other, setup: [add(text: 4), @log::add(text: 5), @far::add(text: 6)]}
			made: App\\Log::make(text: 7)
			chain: App\\Log()::add(text: 8)
			longer: @maker::log()::add(text: 10)::add(text: 11)
			strange: ::any()::add(text: 12)
		decorator:
			App\\Log:
				setup:
				- add(text: 9)
		"""
		let result = try renamed(code, to: "line", ["a.neon": neon])
		XCTAssertEqual(result.files["a.neon"], ["1", "2", "5", "8", "9", "10", "11"].reduce(neon) { $0.replacingOccurrences(of: "text: \($1))", with: "line: \($1))") })
		// Of a service that is nowhere and on the result of an unknown function.
		XCTAssertEqual(result.uncertain, 2)
		// Services of other files, which must agree on the class.
		let using = "services:\n\ta: {create: App\\Other, setup: [@far::add(text: 1), @two::add(text: 2), @next::add(text: 3)]}\n\tfar: {setup: [add(text: 4)]}\n"
		let split = try renamed(code, to: "line", ["a.neon": using, "b.neon": "services:\n\tfar: App\\Log\n\ttwo: App\\Log\n\tnext: @far\n", "c.neon": "services:\n\ttwo: App\\Other\n"])
		XCTAssertEqual(split.files["a.neon"], ["1", "3", "4"].reduce(using) { $0.replacingOccurrences(of: "text: \($1))", with: "line: \($1))") })
		XCTAssertEqual(split.uncertain, 1)
		XCTAssertEqual(try renamed("<?php function go($i^d) {}", to: "key", ["a.neon": "a:\n\tsetup:\n\t\t- ::go(id: 1)\n"]).files["a.neon"], "a:\n\tsetup:\n\t\t- ::go(key: 1)\n")
		// Broken and circular files end.
		for broken in ["services:\n\ta: @b\n\tb: @a\n\tc: {create: @a::add, setup: [add(text: 1)]}\n", String(repeating: "[(", count: 5_000) + "text: 1",
		               String(repeating: "- ", count: 5_000) + "text: 1", "a: ) ] text: 1 (\n - - text: ("] {
			XCTAssertNil(try renamed(code, to: "line", ["a.neon": broken]).files["a.neon"])
		}
	}

	/// The same method of parents and descendants keeps the same names of parameters.
	func testParametersAcrossHierarchy() throws {
		let types = """
		<?php interface Saves { /** @param int $id */ function save($id, $more); }
		abstract class Base implements Saves { function save($id, $more) { return fn() => $id; } }
		class Child extends Base { function save($key, $id) { return $id; } }
		class Other { function save($id) {} }
		$a = new class extends Base { function save($id, $more = 1) { $f = function () use ($id) { return $id; }; } };
		"""
		let result = try renamed("<?php class Last extends Base { function save($i^d, $more) { echo $id; } }", to: "number",
		                         ["types.php": types, "calls.php": "<?php function f(Saves $s, Last $l, Other $o) { $s->save(id: 1); $l->save(id: 2); $o->save(id: 3); }"])
		XCTAssertEqual(result.files["types.php"], """
		<?php interface Saves { /** @param int $number */ function save($number, $more); }
		abstract class Base implements Saves { function save($number, $more) { return fn() => $number; } }
		class Child extends Base { function save($key, $id) { return $id; } }
		class Other { function save($id) {} }
		$a = new class extends Base { function save($number, $more = 1) { $f = function () use ($number) { return $number; }; } };
		""")
		XCTAssertEqual(result.files["calls.php"], "<?php function f(Saves $s, Last $l, Other $o) { $s->save(number: 1); $l->save(number: 2); $o->save(id: 3); }")
		XCTAssertEqual(result.uncertain, 0)
		// A variable of another class of the family is in the way.
		assertRefused(.taken, "<?php class A { function go($i^d) {} }", to: "x", ["b.php": "<?php class B extends A { function go($id) { $x = 1; } }"])
		// What a package declares keeps its name, and so does the rest.
		let outside = try renamed("<?php class A implements I { function go($i^d) {} } class B extends A { function go($id) {} } function f(A $a) { $a->go(id: 1); }", to: "key",
		                          outside: ["vendor.php": "<?php interface I { function go($id); }"])
		XCTAssertEqual(outside.files["main.php"], "<?php class A implements I { function go($key) {} } class B extends A { function go($id) {} } function f(A $a) { $a->go(key: 1); }")
		XCTAssertEqual(outside.uncertain, 1)
		// Constructors and private methods stand alone.
		XCTAssertEqual(try renamed("<?php class A { function __construct($i^d) {} } class B extends A { function __construct($id) {} }", to: "key").files["main.php"],
		               "<?php class A { function __construct($key) {} } class B extends A { function __construct($id) {} }")
	}

	func testMembersInDocComments() throws {
		let main = """
		<?php namespace App;
		/** Uses {@see self::run()} and {@see Tool}. @see Tool::run() */
		class Tool {
			/** @see run() @see Other::run() @link https://run.com/run */
			function r^un() {}
			/** Text run() and Tool::run(). {@see \\App\\Tool::run()}, {@link Child::run()}
			 * @dataProvider run
			 * @covers Tool::run */
			function test() {}
		}
		class Other { function run() {} /** @see parent::run() @see run() */ function x() {} }
		class Child extends Tool { /** @uses parent::run() */ public $x; }
		"""
		XCTAssertEqual(try renamed(main, to: "start").files["main.php"], """
		<?php namespace App;
		/** Uses {@see self::start()} and {@see Tool}. @see Tool::start() */
		class Tool {
			/** @see start() @see Other::run() @link https://run.com/run */
			function start() {}
			/** Text run() and Tool::run(). {@see \\App\\Tool::start()}, {@link Child::start()}
			 * @dataProvider start
			 * @covers Tool::start */
			function test() {}
		}
		class Other { function run() {} /** @see parent::run() @see run() */ function x() {} }
		class Child extends Tool { /** @uses parent::start() */ public $x; }
		""")
		XCTAssertEqual(try renamed("<?php class A { const O^NE = 1; public $ONE; /** @param self::ONE|A::ONE_* $a {@see A::$ONE} */ function f($a) {} }", to: "TWO").files["main.php"],
		               "<?php class A { const TWO = 1; public $ONE; /** @param self::TWO|A::ONE_* $a {@see A::$ONE} */ function f($a) {} }")
		XCTAssertEqual(try renamed("<?php class A { public $o^ne; /** {@see A::$one} {@see A::one()} */ function f() {} }", to: "two").files["main.php"],
		               "<?php class A { public $two; /** {@see A::$two} {@see A::one()} */ function f() {} }")
		XCTAssertEqual(try renamed("<?php /** {@see go()} */ function g^o() {} /** {@see A} */ class A {}", to: "run").files["main.php"], "<?php /** {@see run()} */ function run() {} /** {@see A} */ class A {}")
		XCTAssertEqual(try renamed("<?php /** {@see A} and {@see A::f()}. */ class A^ { function f() {} }", to: "B").files["main.php"], "<?php /** {@see B} and {@see B::f()}. */ class B { function f() {} }")
	}

	func testTraitAdaptations() throws {
		let use = "<?php class U { use T, S { T::log insteadof S; log as other; S::log as private second; } }", traits = "<?php trait T { function l^og() {} }"
		let result = try renamed(traits, to: "write", ["u.php": use, "s.php": "<?php trait S { function no() {} }"])
		XCTAssertEqual(result.files["u.php"], "<?php class U { use T, S { T::write insteadof S; write as other; S::log as private second; } }")
		XCTAssertEqual(try renamed("<?php trait T^ {}", to: "Logs", ["u.php": use]).files["u.php"],
		               "<?php class U { use Logs, S { Logs::log insteadof S; log as other; S::log as private second; } }")
		// The method of the class replaces the private one of the trait.
		XCTAssertEqual(try renamed("<?php trait T { private function l^og() {} function t() { $this->log(); } } class U { use T; private function log() {} } class W extends U { private function log() {} }", to: "write").files["main.php"],
		               "<?php trait T { private function write() {} function t() { $this->write(); } } class U { use T; private function write() {} } class W extends U { private function log() {} }")
	}
}
