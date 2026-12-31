import XCTest
@testable import MinorIDE

final class PHPSignatureHelpTests: XCTestCase {
	private let library = """
	<?php
	namespace Lib;
	class Base {
		/** @param list<string> $names Who is there. */
		public function __construct(protected readonly array $names, #[Attr([1])] private ?int $limit = null) {}
	}
	/** @method static Player make(string $name, int $age = 1) */
	class Player extends Base {
		/**
		 * Finds others.
		 *
		 * And more.
		 *
		 * @param array<int, string> $names Names to look for,
		 *    or none.
		 * @param int $limit
		 * @return static
		 */
		public function find(
			array $names,
			int $limit = 10, // at most
			string|int ...$more,
		): static {}
	}
	function plain() {}
	"""
	private let builtIn = "<?php function array_map(?callable $callback, array $array, array ...$arrays): array {} function trim(string $string, string $characters = \" \\n\") {}"

	/// The label with the active parameter in brackets and its documentation at the caret `|`.
	private func help(_ code: String, path: String = "a.php") throws -> [String]? {
		let index = PHPIndex()
		index.update("lib.php", source: Array(library.utf8))
		index.update("/stubs", source: Array(builtIn.utf8))
		let caret = try XCTUnwrap(code.range(of: "|", options: .backwards)), text = Array(code.replacingCharacters(in: caret, with: "").utf8)
		let offset = code.utf8.distance(from: code.startIndex, to: caret.lowerBound)
		let found = PHPSignatureHelp.find(at: offset, in: text, path: path, index: index) {
			$0 == path ? text : Array(($0 == "lib.php" ? library : builtIn).utf8)
		}
		guard let found else { return nil }
		var label = found.active.label, result: [String] = []
		func add(_ markup: Markup?) { for case .plain(let text) in markup?.blocks ?? [] { result.append(text) } }
		if let active = found.activeParameter {
			let parameter = found.active.parameters[active]
			add(parameter.documentation)
			let range = NSRange(location: parameter.range.lowerBound, length: parameter.range.count)
			label = (label as NSString).replacingCharacters(in: range, with: "[" + (label as NSString).substring(with: range) + "]")
		}
		add(found.active.documentation)
		return [label] + result
	}

	private func label(_ code: String) throws -> String? { try help("<?php use Lib\\Player; $p = new Player([]); " + code)?.first }

	func testShowsTheParameterBeingWritten() throws {
		XCTAssertEqual(try help("<?php $p = new \\Lib\\Player([]); $p->find(|"), [
			"find([array $names], int $limit = 10, string|int ...$more): static",
			"@param array<int, string> $names Names to look for,\n   or none.", "Finds others.",
		])
		XCTAssertEqual(try help("<?php array_map(null, |"), [
			"array_map(?callable $callback, [array $array], array ...$arrays): array", "Applies the callback to the elements of the given arrays",
		])
		XCTAssertEqual(try label("$p->find([1, 2], |3)"), "find(array $names, [int $limit = 10], string|int ...$more): static")
		XCTAssertEqual(try label("$p->find([], 1, 2, 3, |"), "find(array $names, int $limit = 10, [string|int ...$more]): static")
		XCTAssertEqual(try label("trim('a', 'b', |"), #"trim(string $string, string $characters = " \n")"#)
		XCTAssertEqual(try label("Lib\\plain(|)"), "plain()")
		XCTAssertEqual(try label("trim(\"a{$p->find(1, 2)}b, |c\", 1)"), #"trim([string $string], string $characters = " \n")"#)
	}

	func testFindsConstructorsAndDocumentedMethods() throws {
		XCTAssertEqual(try help("<?php new \\Lib\\Player([], |"), ["Base(array $names, [?int $limit = null])"])
		XCTAssertEqual(try label("Player::make('a', |"), "make(string $name, [int $age = 1])")
		XCTAssertEqual(try label("#[Player(|)] class X {}"), "Base([array $names], ?int $limit = null)")
		XCTAssertEqual(try label("class Y extends Player { function __construct() { parent::__construct(|"), "Base([array $names], ?int $limit = null)")
	}

	/// Closures, `f(...)`, names in strings and objects are found through the variable that holds them.
	func testCallsThroughVariables() throws {
		XCTAssertEqual(try help("<?php\n/** Adds. */\n$f = function (int $a, int $b = 1) use ($x): int { return 1; };\n$f(1, |"), ["$f(int $a, [int $b = 1]): int", "Adds."])
		XCTAssertEqual(try label("$f = fn(PrivateKey $key, ?FinalState $s) => 1; (function () use ($f) { $f(|); })();"), "$f([PrivateKey $key], ?FinalState $s)")
		XCTAssertEqual(try label("(fn(int $a) => $a)(|)"), "function([int $a])")
		XCTAssertEqual(try label("$f = trim(...); $f(|)"), #"trim([string $string], string $characters = " \n")"#)
		XCTAssertEqual(try label("$f = $p->find(...); $f([], |)"), "find(array $names, [int $limit = 10], string|int ...$more): static")
		XCTAssertEqual(try label("$f = 'trim'; $f(|)"), #"trim([string $string], string $characters = " \n")"#)
		XCTAssertEqual(try label("$f = fn(int $a) => 1; if ($p) { $f = fn(int $a, int $b) => 1; } $f(1, |)"), "$f(int $a, [int $b])")
		XCTAssertEqual(try label("$f = fn($old) => 1; $f = fn($new) => 1; $f(|)"), "$f([$new])")
		XCTAssertEqual(try help("<?php class I { function __invoke(int $a) {} } (new I)(|"), ["__invoke([int $a])"])
	}

	/// What is given is not known, only what the doc comment says about it.
	func testDocumentedCallbacks() throws {
		func label(_ comment: String, _ call: String = "$run(1, |") throws -> [String]? {
			try help("<?php\n/** \(comment) */\nfunction f(callable $run) { \(call)")
		}
		XCTAssertEqual(try label("@param callable(int $id, ?Player $who=): array<int, string> $run Runs it."), ["$run(int $id, [?Player $who=]): array<int, string>", "Runs it."])
		XCTAssertEqual(try label("@param null|(\\Closure(array{a: int, b: int}, string...): (int|null)) $run"), ["$run(array{a: int, b: int}, [string...]): (int|null)"])
		XCTAssertEqual(try label("@param callable $run\n * @phpstan-param callable(\n *   int $id,\n *   string $name,\n * ): void $run"), ["$run(int $id, [string $name]): void"])
		XCTAssertEqual(try label("@param callable(int $id, string $name) $run", "$run(name: |"), ["$run(int $id, [string $name])"])
		XCTAssertEqual(try label("@param callable(): void $run", "$run(|"), ["$run(): void"])
		for other in ["@param callable $run", "@param callable(int $run) $other", "@param list<callable(int): int> $run", "@param callable(int $run", "@param is_callable(int) $run"] {
			XCTAssertNil(try label(other), other)
		}
		XCTAssertEqual(try label("@param callable(int): int $run", "$run = fn($own) => 1; $run(|"), ["$run([$own])"])
	}

	func testCallbacksInProperties() throws {
		func label(_ members: String, _ callee: String = "($this->run)") throws -> String? {
			try help("<?php class A { \(members) function t() { \(callee)(|")?.first
		}
		XCTAssertEqual(try label("/** @var callable(int $id): void */ private $run;"), "$this->run([int $id]): void")
		XCTAssertEqual(try label("/** @var (callable(int $id): void)|null Runs */ private $run;"), "$this->run([int $id]): void")
		XCTAssertEqual(try label("/** @var (callable(int $id): void)|null Runs */ private static $run;", "(self::$run)"), "self::$run([int $id]): void")
		XCTAssertEqual(try label("/** @param Closure(int $id): void $run */ function __construct(private Closure $run) {}"), "$this->run([int $id]): void")
		XCTAssertEqual(try label("private $run; /** @param callable(int $id): void $do */ function __construct(callable $do) { $this->run = $do; }"), "$this->run([int $id]): void")
		XCTAssertEqual(try label("private $run; function __construct() { $this->run = fn(int $a) => 1; new class { function x() { $this->run = fn($no) => 1; } }; }"), "function([int $a])")
		XCTAssertNil(try label("private $run; function __construct() { $this->run = $this->run; }"))
	}

	func testClassesWithoutName() throws {
		XCTAssertEqual(try help("<?php $a = new class(1, |) { function __construct(private(set) int $a, private PublicKey $b) {} };"), ["class(int $a, [PublicKey $b])"])
		XCTAssertEqual(try label("new class(|) extends Player {};"), "Base([array $names], ?int $limit = null)")
	}

	func testArgumentsWithNames() throws {
		XCTAssertEqual(try label("$p->find(limit: |"), "find(array $names, [int $limit = 10], string|int ...$more): static")
		XCTAssertEqual(try label("$p->find([], limit: 1, |"), "find(array $names, int $limit = 10, string|int ...$more): static")
		XCTAssertEqual(try label("$p->find(true ? 1 : 2, |"), "find(array $names, [int $limit = 10], string|int ...$more): static")
	}

	/// The code after the caret is not part of the unfinished call, and only the innermost call counts.
	func testFindsTheCallAround() throws {
		let find = "find([array $names], int $limit = 10, string|int ...$more): static"
		XCTAssertEqual(try label("function a($x) { if ($x) { $y = (new Player([]))->find(|\n $z = trim($y, 1);\n } }"), find)
		XCTAssertEqual(try label("$p->find([trim('a'), 'x' => (1 + |2)])"), find)
		XCTAssertEqual(try label("$p->find(trim('a', 'b')|, 1)"), find)
		XCTAssertEqual(try label("array_map(fn($a) => $a + |1, [])"), "array_map([?callable $callback], array $array, array ...$arrays): array")
		for code in ["trim('a')|", "trim|('a')", "if (|$p) {}", "array_map(function () { |", "trim('a'); |", "function x(|$a) {}", "unknown(|)", "$p(|)", "$no(|)", "$s = 'no such'; $s(|)"] {
			XCTAssertNil(try label(code), code)
		}
		XCTAssertNil(try help("|"))
	}

	func testTemplates() throws {
		let path = "a.latte", find = "find(array $names, [int $limit = 10], string|int ...$more): static"
		XCTAssertEqual(try help("{varType Lib\\Player $p}\n<b>{$p->find([], |)}</b>", path: path)?.first, find)
		XCTAssertEqual(try help("{varType Lib\\Player $p}\n<b>{$p->find([], |\n</b>", path: path)?.first, find)
		XCTAssertNil(try help("{varType Lib\\Player $p}\n<b>trim(|)</b>", path: path))
	}

	/// The active parameter is bold in the colored signature, the documentation stands below.
	@MainActor
	func testLooksOfTheSignature() throws {
		let saved = EditorView.codeColors
		defer { EditorView.codeColors = saved }
		EditorView.codeColors = .blueSand // it colours every kind
		let help = SignatureHelp(signatures: [.init(label: "find(array $names, int $limit)", documentation: Markup(blocks: [.plain("Finds others.")]),
		                                            parameters: [.init(range: 5..<17), .init(range: 19..<29)])], activeSignature: 0, activeParameter: 1)
		let text = SignatureHelpController.text(help, language: "PHP", font: .monospacedSystemFont(ofSize: 12, weight: .regular),
		                                        appearance: try XCTUnwrap(NSAppearance(named: .aqua)))
		XCTAssertEqual(text.string, "find(array $names, int $limit)\nFinds others.")
		func isBold(_ at: Int) -> Bool { (text.attribute(.font, at: at, effectiveRange: nil) as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold) == true }
		XCTAssertEqual([0, 6, 20, 28].map(isBold), [false, false, true, true])
		XCTAssertNotEqual(text.attribute(.foregroundColor, at: 24, effectiveRange: nil) as? NSColor, .labelColor)
	}
}
