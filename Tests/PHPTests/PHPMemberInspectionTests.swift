import XCTest
@testable import MinorIDE

final class PHPMemberInspectionTests: XCTestCase {
	private static let library = """
	<?php namespace { class stdClass {} function compact(...$a) {} }
	namespace Nette { trait SmartObject { function __call($n, $a) {} function &__get($n) {} } }
	namespace Lib {
		interface Shape { function area(int $a, $b = 1); }
		class Base { public int $size; private function hidden() {} static function make(): static {} function self(): Base {} }
		class User extends Base implements Shape { public Base $base; function __construct(string $name, int $age = 0) {} function area(int $a, $b = 1) {} function any(...$x) {} function all() { return func_get_args(); } }
		class Magic { function __call($n, $a) {} function __get($n) {} }
		class Half extends \\Vendor\\Missing {}
		class Smart { use \\Nette\\SmartObject; public $onClick; function run() {} }
		#[\\AllowDynamicProperties] class Loose {}
		enum Suit { case A; }
		function help(int $a, $b = null) {}
	}
	"""

	private func found(_ body: String) -> [String] {
		let index = PHPIndex()
		index.update("lib.php", source: Array(Self.library.utf8))
		let tree = PHPParser.parse(Array(("<?php namespace App; use Lib\\{User, Base, Magic, Half, Smart, Loose, Suit, Shape}; use function Lib\\help;\n" + body).utf8))
		XCTAssertEqual(tree.diagnostics, [])
		return PHPInspection.problems(in: tree, path: "main.php", index: index, unknownNames: true)
			.filter { $0.kind != .unusedImport }.map { "\($0.kind) \($0.name)" + ($0.limit + $0.count > 0 ? " \($0.count)/\($0.limit)" : "") }
	}

	func testUnknownMembers() {
		XCTAssertEqual(found("""
		class A extends Base {
			private User $user;
			function f(User $u, ?Shape $s, User|Magic $m) {
				$this->nope(); $this->size; $this->user->base->lost; $u->AREA(1); $u->gone(); $m->gone();
				$n = new User('a'); $n->self()->bad; $n::make()->away(); User::none(); parent::x(); Suit::cases(); Suit::A->name;
				fn() => $u->arrow();
			}
		}
		"""), ["unknownMethod A::nope()", "unknownProperty Base::$lost", "unknownMethod User::gone()",
		       "unknownProperty Base::$bad", "unknownMethod User::away()", "unknownMethod User::none()", "unknownMethod Base::x()",
		       "unknownMethod User::arrow()"])
	}

	func testUnsureMembersAreLeftAlone() {
		XCTAssertEqual(found("""
		trait T { function t() { $this->any(); } }
		class A {
			private Base $base;
			function a(Half $h, Magic $m, Loose $l, $x, \\stdClass $o, Smart $s) { $h->x(); $m->x; $l->x = 1; $x->y(); $o->z; $s->onClick(); $s->run; }
			function i(Shape $s) { $s->gone(); $s->lost; }
			function b(Base $b) { if ($b instanceof User) { $b->area(1); } }
			function c(Base $b) { $b = $this->load(); $b->area(1); }
			function d(User $u) { return isset($u->maybe, $u->x->y) || ($u->other ?? null); }
			function e() { $this->base = new User('a'); $this->base->area(1); }
			function load() { return null; }
			function g(iterable $all) { foreach ($all as $u) { $u->what(); } $name = 'x'; $this->$name(); }
		}
		"""), [])
	}

	func testArguments() {
		XCTAssertEqual(found("""
		class A { function f(User $u, array $all) {
			new User; new User('a', 1, 2); help(); help(1, 2, 3); help(...$all); help(b: 1); $u->area(); $u->any(1, 2, 3); $u->all(1);
			help(...); $u->area(...); new Base(1);
		} }
		"""), ["missingArguments User 0/1", "extraArguments User 3/2", "missingArguments help 0/1", "extraArguments help 3/2", "missingArguments area 0/1"])
	}

	func testUnused() {
		XCTAssertEqual(found("""
		class A {
			private const USED = 1, IDLE = 2;
			private $kept, $idle, $byName;
			#[Marked] private $marked;
			function __construct(private int $promoted, private int $lost, private int $read) { echo $promoted; }
			private function called() {} private function idle() {} private function named() {}
			function f(&$out, $in) {
				$dead = 1; $dead = 2; $used = 3; $text = 4; $closed = 5; $out = 6; $in = 7; $ref = &$used; $chain = $inner = 8;
				echo "a $text"; $this->kept = self::USED; $this->called(); usort($in, [$this, 'named']); return [function () use ($closed) {}, 'byName', $this->read];
			}
			function g() { $a = 1; return compact('a'); }
			function h() { $a = 1; $n = 'a'; return $$n; }
		}
		class Marked {}
		function usort($a, $b) {}
		"""), ["unusedPrivate IDLE", "unusedPrivate $idle", "unusedPrivate $lost", "unusedPrivate idle", "unusedVariable $dead", "unusedVariable $dead", "unusedVariable $chain"])
	}

	private func values(_ body: String) -> [String] {
		found(body).filter { $0.hasPrefix("missingValue") || $0.hasPrefix("partialValue") }
	}

	func testVariablesWithoutValue() {
		XCTAssertEqual(values("""
		function a($p) { echo $none, $p, $this; $late .= 'x'; return fn($x) => $x + $arrow; }
		function b($ok) { if ($ok) { $x = 1; } echo $x; echo $x; }
		function c($a) { if ($a === 1) { $x = 1; } elseif ($a === 2) { $y = 1; } else { $x = 2; } return [$x, $y]; }
		function d() { try { $x = help(1); } catch (\\Exception $e) { $y = 1; } return $x; }
		function e() { return function () { return $outer; }; }
		function f() { $text = "a $lost {$gone['x']}"; $a[] = 1; $b['x'] = $a; return [$text, $b]; }
		"""), ["missingValue $none", "missingValue $late", "missingValue $arrow", "partialValue $x", "partialValue $x", "partialValue $y",
		       "partialValue $x", "missingValue $outer", "missingValue $lost", "missingValue $gone"])
	}

	func testVariablesThatMayHaveValueAreLeftAlone() {
		XCTAssertEqual(values("""
		function a($ok) { if ($ok) { $x = 1; } if ($ok) { echo $x; } echo $ok ? $x : 0, $ok && $x; }
		function b($ok) { if ($ok) { $x = 1; } else { $this->redirect('x'); } return $x; }
		function c($ok) { if ($ok) { $x = 1; } if (!$ok) { return 0; } return $x; }
		function d($ok) { if ($ok) { $x = 1; } if (!$ok) { $x = 2; } return $x; }
		function e($all) { foreach ($all as $i => [$a, 'k' => $b]) { if ($i === 0) { $x = 1; } echo $x, $last ?? '', $a, $b; $last = $i; $seen = 1; if ($i) { echo $seen; } } return [$x, $i]; }
		function f() { if (isset($x)) { echo $x; } preg($p, $m); echo $m[1]; $o->call($out); return $out; }
		function g($k) { switch ($k) { case 1: $x = 1; break; case 2: $x = 2; } return $x; }
		function h() { /** @var int $given */ echo $given; extract([]); }
		function i() { try { $x = 1; } catch (\\Exception $e) { throw $e; } finally { echo $x; } return $x; }
		function j() { static $s, $t = 1; global $g; [$a, list($b)] = [1, [2]]; return [$s, $t, $g, $a, $b, $_GET, $GLOBALS]; }
		function k() { $f = function () use (&$f, &$n) { return $n; }; while ($row = next1()) { $last = $row; } return [$f, $last]; }
		function l($ok) { if ($ok) { return 1; } elseif (($m = help(1)) && $m->x) { return $m; } while (true) { try { $r = 1; break; } catch (\\Exception) { continue; } } return $r; }
		function m($a) { if (!$a) { return 1; } elseif (($r = help(1)) === false) { echo 'no'; } else { echo $r; } return $r; }
		function n($ok) { if ($ok) { $x = 1; } else { while (true) { if (help(1)) { $x = 2; break; } } } return $x; }
		function o($all) { try { $x = help(1); } catch (\\Exception $e) { foreach ($all as $one) { if ($one) { $x = $one; break; } } } return $x; }
		class R { private $all; function n() { $this->all = &$this->ref($key)->all[$key]; } function &ref(&$k) { $k = 1; return $this; } }
		echo $template;
		"""), ["missingValue $o"])
	}

	func testConstants() {
		XCTAssertEqual(found("""
		interface Limits { const MAX = 1; }
		abstract class A extends Base implements Limits { const OWN = 1; function f(A $a, Half $h) {
			return [self::OWN, self::MAX, A::MAX, Suit::A, A::class, static::LATER, $a::LATER, Half::X, self::LOST, Suit::B, parent::OWN]; } }
		function f() { return defined('App\\\\A::X') ? A::X : null; }
		"""), ["unknownConstant A::LOST", "unknownConstant Suit::B", "unknownConstant Base::OWN", "unknownFunction App\\defined"])
	}

	func testTypes() {
		let body = """
		function take(int $i, ?string $s = '', array $a = [], Base $b = null, callable $c = null, int|float $n = 0) {}
		function text(): string {} function maybe(): ?string {} function word(string $w) {} function flag(bool $b) {}
		function f(array $list, string $text, ?int $some, $free) {
			take(null); take([]); take('abc'); take('12'); take(1.5); take(true); take(new Base); take(1, null, null, null, null);
			take(1, [], 'x', 'y', 5); take($list); take($text, $text); take($some); take($free); take(text()); word(maybe()); word(null ?: 'a');
			word($text . 1); word((int) $text); flag($text === 'a'); $list = 1; take($list); fn($text) => take(1, [], $text); take(n: 'x', i: []);
		}
		"""
		let always = ["wrongArgument take 1/0", "wrongArgument take 1/0", "wrongArgument take 1/0", "wrongArgument take 1/0", "wrongArgument take 3/0",
		              "wrongArgument take 2/0", "wrongArgument take 3/0", "wrongArgument take 4/0", "wrongArgument take 5/0"]
		XCTAssertEqual(found(body).filter { $0.hasPrefix("wrong") }, always + ["wrongArgument take 2/0"])
		let strict = found("declare(strict_types=1);\n" + body).filter { $0.hasPrefix("wrong") }
		// '12', 1.5, true, $text, text() and (int) more.
		XCTAssertEqual(strict.count, always.count + 7)
	}

	func testReturnedTypes() {
		XCTAssertEqual(found("""
		class B extends Base {}
		class A extends Base {
			function a(): int { if (1) { return null; } return []; }
			function b(): ?Shape { return new Base; }
			function c(): User { return new User('a'); }
			function d(): Base { return new B; }
			function e(Base $b): B { return $b; }
			function f(B $b): User { return $b; }
			function g(Base $b): Shape { return $b; }
			function h(): iterable { yield 1; return 'x'; }
			function n(): \\Generator { yield 1; return new Base; }
			function i(): static { return new self; }
			function j(): self { return $this; }
			function l(): void { return; }
			function m(): Half { return new Base; }
		}
		""").filter { $0.hasPrefix("wrong") }, ["wrongReturn a", "wrongReturn a", "wrongReturn b", "wrongReturn f"])
	}

	func testDeprecated() {
		let index = PHPIndex()
		index.update("lib.php", source: Array("""
		<?php namespace Lib;
		/** Text about @deprecated things. */ function fine() {}
		/**
		 * Old.
		 * @deprecated use fine()
		 */
		function old() {}
		#[\\Deprecated] function marked() {}
		/** @deprecated */ class Gone { function __construct(int $a) {} }
		class Kept {
			/** @deprecated */ const OLD = 1;
			const NEW = 2;
			/** @deprecated */ function off() { old(); }
			static function on() {}
		}
		""".utf8))
		func found(_ body: String) -> [String] {
			PHPInspection.problems(in: PHPParser.parse(Array("<?php use function Lib\\{old, fine, marked}; use Lib\\{Gone, Kept};\n\(body)".utf8)), path: "main.php", index: index, unknownNames: true)
				.filter { $0.kind == .deprecated }.map(\.name)
		}
		XCTAssertEqual(found("function f(Kept $k) { fine(); old(); marked(); new Gone(1); $k->off(); Kept::on(); return [Kept::OLD, Kept::NEW]; }"), ["old", "marked", "Gone", "off", "OLD"])
		XCTAssertEqual(found("/** @deprecated */ function f() { old(); } function g() { if (PHP_VERSION_ID < 80000) { old(); } }"), [])
	}

	/// Set MINORIDE_PHP_PROJECT to a folder with a PHP project and MINORIDE_PHP_REPORT to a file for what is reported in it. Skipped otherwise.
	func testRealProject() throws {
		guard let folder = ProcessInfo.processInfo.environment["MINORIDE_PHP_PROJECT"] else { throw XCTSkip("no project given") }
		let root = URL(fileURLWithPath: folder), index = PHPIndex()
		var own: [String: [UInt8]] = [:]
		for case let url as URL in try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)) where url.pathExtension == "php" {
			guard let data = try? Data(contentsOf: url) else { continue }
			let path = String(url.path.dropFirst(root.path.count + 1))
			index.update(path, source: [UInt8](data))
			if !path.contains("vendor/"), !path.contains("temp/"), !path.contains("node_modules/") { own[path] = [UInt8](data) }
		}
		if let stubs = ProcessInfo.processInfo.environment["MINORIDE_PHP_STUBS"] { index.update("stubs", source: [UInt8](try Data(contentsOf: URL(fileURLWithPath: stubs)))) }
		var counts: [String: Int] = [:], lines: [String] = [], members = 0.0
		let start = Date()
		for (path, source) in own.sorted(by: { $0.key < $1.key }) {
			let tree = PHPParser.parse(source)
			guard tree.diagnostics.isEmpty else { continue }
			let begin = Date()
			_ = PHPMemberInspector.problems(in: tree, path: path, index: index, unknownNames: true)
			members += Date().timeIntervalSince(begin)
			for problem in PHPInspection.problems(in: tree, path: path, index: index, unknownNames: true) {
				counts["\(problem.kind)", default: 0] += 1
				let line = source[..<problem.range.lowerBound].count { $0 == 0x0A } + 1
				lines.append("\(problem.kind) \(problem.name) \(problem.count)/\(problem.limit) \(path):\(line)")
			}
		}
		lines.append("files \(own.count) in \(Date().timeIntervalSince(start)) s, members \(members) s \(counts)")
		try Data(lines.joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: XCTUnwrap(ProcessInfo.processInfo.environment["MINORIDE_PHP_REPORT"])))
	}
}
