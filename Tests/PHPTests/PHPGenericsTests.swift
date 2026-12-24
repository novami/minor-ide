import XCTest
@testable import MinorIDE

/// Types that depend on how the code is used.
final class PHPGenericsTests: XCTestCase {
	private let library = """
	<?php
	namespace Lib;
	class Row { public function delete() {} }
	class User extends Row { public function email() {} }
	class Mail { public function send() {} }
	/**
	 * @template T of Row
	 * @implements \\Iterator<T>
	 */
	class Selection implements \\Iterator {
		/** @return static<T> */
		public function where(string $condition): static {}
		/** @return ?T */
		public function fetch(): ?Row {}
		/** @return array<T> */
		public function fetchAll(): array {}
		/**
		 * @template R
		 * @param callable(T): R $callback
		 * @return list<R>
		 */
		public function map(callable $callback): array {}
	}
	/** @extends Selection<User> */
	class Users extends Selection {}
	class Container {
		/**
		 * @template T of object
		 * @param  class-string<T>  $type
		 * @return ($throw is true ? T : ?T)
		 */
		public function getByType(string $type, bool $throw = true): ?object {}
	}
	/** @template TValue */
	class Box {
		/** @param TValue $value */
		public function __construct(private mixed $value) {}
		/** @return TValue */
		public function open() {}
	}
	/**
	 * @phpstan-type Pair array{user: User, mail: Mail}
	 */
	class Shapes {
		/**
		 * @return array{
		 *     user: User,
		 *     'mail'?: Mail,
		 *     nested: array{list: list<User>},
		 * }
		 */
		public function load(): array {}
		/** @return Pair */
		public function pair(): array {}
		/** @return list<Pair> */
		public function pairs(): array {}
		/**
		 * @return array
		 * @phpstan-return array<int, Mail>
		 */
		public function mails(): array {}
	}
	enum Size: string { case Big = 'b'; public function label() {} }
	"""

	/// The methods offered at `^`.
	private func members(_ code: String) -> [String] {
		var bytes = Array(("<?php use Lib\\{Box, Container, Mail, Row, Selection, Shapes, Size, User, Users}; " + code).utf8)
		guard let offset = bytes.firstIndex(of: UInt8(ascii: "^")) else { return [] }
		bytes.remove(at: offset)
		let index = PHPIndex()
		index.update("lib.php", source: Array(library.utf8))
		index.update("stubs.php", source: Array("""
		<?php class stdClass {} class Closure {} interface Iterator {}
		function array_map(?callable $callback, array $array, array ...$arrays): array {}
		function array_filter(array $array, ?callable $callback = null, int $mode = 0): array {}
		function array_values(array $array): array {}
		function reset(array|object &$array): mixed {}
		function usort(array &$array, callable $callback): true {}
		""".utf8))
		return PHPCompletion.proposals(at: offset, source: bytes, path: "main.php", index: index).items.map(\.label)
	}

	private let user = ["delete", "email"], mail = ["send"]

	func testTemplatesOfAClass() {
		XCTAssertEqual(members("/** @param Selection<User> $s */ function f(Selection $s) { $s->fetch()->^ }"), user)
		XCTAssertEqual(members("/** @param Selection<User> $s */ function f($s) { foreach ($s->where('a')->where('b') as $u) { $u->^ } }"), user)
		XCTAssertEqual(members("/** @param Selection<User> $s */ function f($s) { $s->fetchAll()[1]->^ }"), user)
		XCTAssertEqual(members("function f(Users $s) { $s->where('a')->fetch()->^ }"), user)
		XCTAssertEqual(members("function f(Users $s) { foreach ($s as $u) { $u->^ } }"), user)
		// Without arguments a template is what it is at least.
		XCTAssertEqual(members("function f(Selection $s) { foreach ($s as $u) { $u->^ } }"), ["delete"])
		XCTAssertEqual(members("$b = new Box(new User); $b->open()->^"), user)
		XCTAssertEqual(members("/** @template T of User */ class Own { /** @param T $x */ function f($x) { $x->^ } }"), user)
	}

	func testTemplatesOfAFunction() {
		XCTAssertEqual(members("function f(Container $c) { $c->getByType(User::class)->^ }"), user)
		XCTAssertEqual(members("function f(Container $c) { $c->getByType(throw: false, type: Mail::class)->^ }"), mail)
		XCTAssertEqual(members("$name = User::class; $x = new $name; $x->^"), user)
		XCTAssertEqual(members("/** @template T of object @param class-string<T> $c @return T */\nabstract class A { /**\n * @template T of object\n * @param class-string<T> $c\n * @return T\n */ function service($c) {} function t() { $this->service(Mail::class)->^ } }"), mail)
	}

	func testTagsOnOneLine() {
		let code = "class A { /** @template T of object @param class-string<T> $c @return T */ function service($c) {} function t() { "
		XCTAssertEqual(members(code + "$this->service(Mail::class)->^ } }"), mail)
	}

	func testCallbacks() {
		XCTAssertEqual(members("function f(Users $s) { $s->map(fn($u) => $u->^); }"), user)
		XCTAssertEqual(members("function f(Users $s) { $s->map(function ($u) { return new Mail; })[0]->^ }"), mail)
		XCTAssertEqual(members("/** @param User[] $all */ function f(array $all) { array_map(static fn($u) => $u->^, $all); }"), user)
		XCTAssertEqual(members("/** @param User[] $all */ function f(array $all) { array_map(fn($u) => new Mail, $all)[0]->^ }"), mail)
		XCTAssertEqual(members("/** @param User[] $all */ function f(array $all) { array_values(array_filter($all, fn($u) => true))[0]->^ }"), user)
		XCTAssertEqual(members("/** @param User[] $all */ function f(array $all) { usort($all, fn($a, $b) => $b->^); }"), user)
		XCTAssertEqual(members("$make = fn() => new Mail; $make()->^"), mail)
		XCTAssertEqual(members("$c = new Container; $u = $c->getByType(User::class); $f = function () use ($u) { $u->^ };"), user)
	}

	func testKeys() {
		XCTAssertEqual(members("function f(Shapes $s) { $s->load()['user']->^ }"), user)
		XCTAssertEqual(members("function f(Shapes $s) { $s->load()['mail']->^ }"), mail)
		XCTAssertEqual(members("function f(Shapes $s) { foreach ($s->load()['nested']['list'] as $u) { $u->^ } }"), user)
		XCTAssertEqual(members("function f(Shapes $s) { $s->pair()['mail']->^ }"), mail)
		XCTAssertEqual(members("function f(Shapes $s) { foreach ($s->pairs() as ['user' => $u]) { $u->^ } }"), user)
		XCTAssertEqual(members("function f(Shapes $s) { $s->mails()[0]->^ }"), mail)
		XCTAssertEqual(members("$d = ['a' => new User, 'b' => new Mail]; $d['b']->^"), mail)
		XCTAssertEqual(members("[$a, [, $b]] = [new User, [1, new Mail]]; $b->^"), mail)
		XCTAssertEqual(members("$all = []; foreach ($x as $y) { $all[] = new User; } foreach ($all as $u) { $u->^ }"), user)
		XCTAssertEqual(members("$o = (object) ['u' => new User]; $o->u->^"), user)
	}

	func testChecks() {
		XCTAssertEqual(members("function f($x) { if (is_a($x, User::class)) { $x->^ } }"), user)
		XCTAssertEqual(members("function f($x) { if ($x::class === User::class) { $x->^ } }"), user)
		XCTAssertEqual(members("function f($x) { return match (true) { $x instanceof Mail => 1, $x instanceof User => $x->^ }; }"), user)
		XCTAssertEqual(members("function f($x) { return match ($x::class) { User::class => $x->^ }; }"), user)
		XCTAssertEqual(members("class A { public $x; function f() { if (!$this->x instanceof User) { return; } $this->x->^ } }"), user)
		XCTAssertEqual(members("class A { public Mail $x; function f() { if ($this->x instanceof User) { $this->x = new Mail; $this->x->^ } } }"), mail)
		// What comes after the check says more.
		XCTAssertEqual(members("function f($x) { if (!$x instanceof User) { return; } $x = new Mail; $x->^ }"), mail)
	}

	func testEnumsAndResults() {
		XCTAssertEqual(members("Size::from('b')->^"), ["label"])
		XCTAssertEqual(members("foreach (Size::cases() as $s) { $s->^ }"), ["label"])
		XCTAssertEqual(members("$x = match ($a) { 1 => new User, default => null }; $x->^"), user)
		XCTAssertEqual(members("$x = new class extends User {}; $x->^"), user)
	}

	func testDocumentation() {
		let comment = PHPDocComment("""
		/**
		 * @param 'a'|'b' $mode one of (them
		 * @param Foo::BAR|User $user
		 * @param callable(User $a, int=): Mail $call
		 * @return array<int, Selection<covariant User>>
		 */
		""")
		XCTAssertEqual(comment.parameters["user"]?.classes, ["User"])
		XCTAssertEqual(comment.parameters["mode"]?.isEmpty, true)
		XCTAssertEqual(comment.parameters["call"]?.callables.first?.arguments.map(\.classes), [["User"], ["int"], ["Mail"]])
		let type = comment.returns?.resolved(in: PHPNameScope(), owner: nil)
		XCTAssertEqual(type?.text(static: "A"), "array<\\Selection<\\User>>")
	}

	/// Types that use themselves end.
	func testHostileTypes() {
		XCTAssertEqual(members("/** @template T\n * @extends Loop<Loop<T>> */ class Loop extends Loop { /** @return T */ function a() {} } (new Loop)->a()->^"), [])
		XCTAssertEqual(members("$x = [$x]; $x = [$x, $x]; $x[0][0]->^"), [])
		XCTAssertEqual(members("$f = fn($a) => array_map($f, $a); $f($f)->^"), [])
		XCTAssertEqual(members("/** @return " + String(repeating: "array{a: ", count: 200) + " */ function g() {} g()['a']->^"), [])
	}
}
