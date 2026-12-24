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
