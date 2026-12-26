import XCTest
@testable import MinorIDE

final class PHPChangeSignatureTests: XCTestCase {
	/// The files after changing the function at `^` in `main.php` to take `list`.
	private func changed(_ main: String, to list: String, _ others: [String: String] = [:]) throws -> [String: String] {
		var bytes = Array(main.utf8)
		let offset = try XCTUnwrap(bytes.firstIndex(of: UInt8(ascii: "^")))
		bytes.remove(at: offset)
		var all = others.mapValues { Array($0.utf8) }
		all["main.php"] = bytes
		let index = PHPIndex()
		for (path, source) in all { index.update(path, source: source) }
		let change = try PHPChangeSignature.prepare(at: offset, source: bytes, path: "main.php", index: index,
		                                            files: Array(all.keys)) { all[$0] }
		let plan = try change.plan(to: list)
		var texts: [String: String] = [:]
		for (path, edits) in plan.edits {
			var text = all[path] ?? []
			for edit in edits.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
				text.replaceSubrange(Int(edit.range.lowerBound)..<Int(edit.range.upperBound), with: Array(edit.text.utf8))
			}
			texts[path] = String(decoding: text, as: UTF8.self)
		}
		return texts
	}

	func testReorderRemoveAndAddInFunctionAndCalls() throws {
		let result = try changed("<?php\nfunction f^oo(int $a, string $b, $c = 1) {}\nfoo(1, 'x', 2);\nfoo(1, 'y');\n",
		                         to: "string $b, int $a, $d = null")
		XCTAssertEqual(result["main.php"],
		               "<?php\nfunction foo(string $b, int $a, $d = null) {}\nfoo('x', 1);\nfoo('y', 1);\n")
	}

	func testMethodWithOverrideAndCallers() throws {
		let result = try changed("<?php\ninterface I { function ru^n(int $a, int $b); }\n", to: "int $b",
		                         ["B.php": "<?php\nclass B implements I { function run(int $a, int $b) {} }\n",
		                          "use.php": "<?php\nfunction t(B $x) { $x->run(1, 2); }\n"])
		XCTAssertEqual(result["main.php"], "<?php\ninterface I { function run(int $b); }\n")
		XCTAssertEqual(result["B.php"], "<?php\nclass B implements I { function run(int $b) {} }\n")
		XCTAssertEqual(result["use.php"], "<?php\nfunction t(B $x) { $x->run(2); }\n")
	}

	func testConstructorCalls() throws {
		let result = try changed("<?php\nclass A { function __cons^truct(public int $a, public int $b = 2) {} }\nnew A(1, 3);\n",
		                         to: "public int $b = 2, public int $a = 0")
		XCTAssertEqual(result["main.php"],
		               "<?php\nclass A { function __construct(public int $b = 2, public int $a = 0) {} }\nnew A(3, 1);\n")
	}

	func testPossibleCalls() throws {
		let text = "<?php class A { function run($a, $b) {} } class B { function run($a, $b) {} } function f(A|B $m, $x) { $m->run(1, 2); $x->run(3, 4); $x->run($x->run(5, 6), 7); $x->run(8); [$x, 'run']; }"
		let source = Array(text.utf8), index = PHPIndex()
		index.update("a.php", source: source)
		let change = try PHPChangeSignature.prepare(at: 26, source: source, path: "a.php", index: index, files: ["a.php"]) { _ in source }
		let plan = try change.plan(to: "$b, $a")
		XCTAssertEqual(plan.edits["a.php"]?.count, 1)
		XCTAssertEqual(plan.possible.map(\.text), ["2, 1", "4, 3", "7, $x->run(5, 6)", nil, nil, nil])
		XCTAssertEqual(plan.possible.map(\.place.reason), [.elsewhere, .unknownType, .unknownType, .unknownType, .unknownType, .text])
		XCTAssertEqual([change.uncertain, change.hidden], [6, 0])
		// A new parameter with a default leaves every call right.
		XCTAssertEqual(try change.plan(to: "$a, $b, $c = 1").possible.map(\.text), [nil, nil])
	}

	func testKeepsMultilineList() throws {
		let result = try changed("<?php\nfunction f^oo(\n\t$a,\n\t$b,\n) {}\n", to: "$b, $a")
		XCTAssertEqual(result["main.php"], "<?php\nfunction foo(\n\t$b,\n\t$a,\n) {}\n")
	}

	func testRefusals() throws {
		XCTAssertThrowsError(try changed("<?php\nfunction f^oo($a) {}\n", to: "$a, $x")) {
			XCTAssertEqual($0 as? PHPChangeSignature.Refusal, .needsDefault("$x"), "\($0)")
		}
		XCTAssertThrowsError(try changed("<?php\nfunction f^oo($a) { return $a; }\n", to: "")) {
			XCTAssertEqual($0 as? PHPChangeSignature.Refusal, .inUse("$a"), "\($0)")
		}
		XCTAssertThrowsError(try changed("<?php\nfunction f^oo($a, $b) {}\nfoo(1, ...$x);\n", to: "$b, $a")) {
			XCTAssertEqual($0 as? PHPChangeSignature.Refusal, .unsupportedCalls(1), "\($0)")
		}
		XCTAssertThrowsError(try changed("<?php\nfunction f^oo($a, $b) {}\nfoo(g(), 2);\n", to: "$b")) {
			XCTAssertEqual($0 as? PHPChangeSignature.Refusal, .sideEffects, "\($0)")
		}
		XCTAssertThrowsError(try changed("<?php\nfunction f^oo($a, $b) {}\nfoo(g(), h());\n", to: "$b, $a")) {
			XCTAssertEqual($0 as? PHPChangeSignature.Refusal, .sideEffects, "\($0)")
		}
		XCTAssertThrowsError(try changed("<?php\nclass A { function __cons^truct($a) {} }\nclass B extends A {}\n", to: "")) {
			XCTAssertEqual($0 as? PHPChangeSignature.Refusal, .hasSubclasses, "\($0)")
		}
	}

	func testHostileDeclarationsDocCommentsAndNeonCannotCrash() throws {
		XCTAssertThrowsError(try changed("<?php\nfunction f^oo($a, $a) {}\n", to: "$a")) {
			XCTAssertEqual($0 as? PHPChangeSignature.Refusal, .unsupported, "\($0)")
		}
		let doc = try changed("<?php\n/**\n * @param int $a\n * @param-out int $a\n */\nfunction f^oo($a) {}\n",
		                      to: "$a, $b = 1")
		XCTAssertEqual(doc["main.php"],
		               "<?php\n/**\n * @param int $a\n * @param-out int $a\n */\nfunction foo($a, $b = 1) {}\n")
		let neon = "services:\n\ta:\n\t\tfactory: @b\n\t\tsetup:\n\t\t\t- run(1, 2)\n\tb:\n\t\tfactory: @a\n\t\textends: b\n"
		let cycle = try changed("<?php\nclass A { function ru^n($x, $y) {} }\n", to: "$y, $x", ["c.neon": neon])
		XCTAssertNotNil(cycle["main.php"])
	}

	func testNamedArgumentsDocCommentAndOverrideTypes() throws {
		let result = try changed("""
		<?php
		class A {
			/**
			 * Runs.
			 *
			 * @param int $a First
			 * @param string $b Second
			 * @return void
			 */
			function ru^n(int $a, string $b = 'x', $c = 1) {}
		}
		(new A)->run(1, c: 3);
		(new A)->run(b: 'y', a: 2);
		""", to: "$c = 1, string $b = 'x'", ["B.php": "<?php\nclass B extends A { function run(float $a, ?string $b = null, $c = 1) {} }\n"])
		XCTAssertEqual(result["main.php"], """
		<?php
		class A {
			/**
			 * Runs.
			 *
			 * @param string $b Second
			 * @return void
			 */
			function run($c = 1, string $b = 'x') {}
		}
		(new A)->run(c: 3);
		(new A)->run(b: 'y');
		""")
		XCTAssertEqual(result["B.php"], "<?php\nclass B extends A { function run($c = 1, ?string $b = null) {} }\n")
	}

	func testUnpackedCallsExtraArgumentsAndLongParamTags() throws {
		// Appending keeps unpacked and first-class calls right.
		let appended = try changed("<?php\nfunction f^oo($a) {}\nfoo(...$x);\n$f = foo(...);\nfoo(1);\n", to: "$a, $b = 2")
		XCTAssertEqual(appended["main.php"], "<?php\nfunction foo($a, $b = 2) {}\nfoo(...$x);\n$f = foo(...);\nfoo(1);\n")
		XCTAssertThrowsError(try changed("<?php\nfunction f^oo($a, $b) {}\nfoo(...$x);\n", to: "$b, $a")) {
			XCTAssertEqual($0 as? PHPChangeSignature.Refusal, .unsupportedCalls(1), "\($0)")
		}
		// Arguments no parameter takes are dropped with the parameter's neighbours.
		let extra = try changed("<?php\nfunction f^oo($a, $b) {}\nfoo(1, 2, 3);\n", to: "$b, $a")
		XCTAssertEqual(extra["main.php"], "<?php\nfunction foo($b, $a) {}\nfoo(2, 1);\n")
		XCTAssertThrowsError(try changed("<?php\nfunction f^oo($a) { return func_get_args(); }\nfoo(1, 2);\n", to: "$a, $b = 1")) {
			XCTAssertEqual($0 as? PHPChangeSignature.Refusal, .unsupportedCalls(1), "\($0)")
		}
		let docs = try changed("""
		<?php
		/**
		 * @param int $a First
		 *   and more
		 * @param int $b Second
		 */
		function f^oo($a, $b) {}
		""", to: "$b, $a")
		XCTAssertEqual(docs["main.php"], """
		<?php
		/**
		 * @param int $b Second
		 * @param int $a First
		 *   and more
		 */
		function foo($b, $a) {}
		""")
	}

	func testTemplatesAndCallsOnUnknownTypes() throws {
		let result = try changed("<?php\nclass A { function ru^n($a, $b) {} }\n", to: "$b, $a", [
			"t.latte": "{varType A $a}\n{$a->run(1, 2)}\n",
			"u.php": "<?php\nfunction t($x) { $x->run(3, 4); }\n",
		])
		XCTAssertEqual(result["t.latte"], "{varType A $a}\n{$a->run(2, 1)}\n")
		XCTAssertEqual(result["u.php"], "<?php\nfunction t($x) { $x->run(4, 3); }\n")
	}

	func testCallsOnUnknownTypesStayWhenAnotherMethodHasTheName() throws {
		let result = try changed("<?php\nclass A { function ru^n($a, $b) {} }\n", to: "$b, $a", [
			"o.php": "<?php\nclass O { function run() {} }\n",
			"u.php": "<?php\nfunction t($x) { $x->run(3, 4); }\n",
		])
		XCTAssertNil(result["u.php"])
	}

	func testNestedCallsStringsAndQualifiedNames() throws {
		let nested = try changed("<?php\nfunction f^oo($a, $b) {}\nfoo(foo(1, 2), 3);\n", to: "$b, $a")
		XCTAssertEqual(nested["main.php"], "<?php\nfunction foo($b, $a) {}\nfoo(3, foo(2, 1));\n")
		XCTAssertThrowsError(try changed("<?php\nfunction f^oo($a, $b = M::X) {}\nfoo(1);\n", to: "$b = M::X, $a")) {
			XCTAssertEqual($0 as? PHPChangeSignature.Refusal, .needsQualified, "\($0)")
		}
		XCTAssertThrowsError(try changed("<?php\nclass A { function ru^n($a) {} }\n", to: "$a, ?Foo $b = null",
		                                 ["B.php": "<?php\nclass B extends A { function run($a) {} }\n"])) {
			XCTAssertEqual($0 as? PHPChangeSignature.Refusal, .needsQualified, "\($0)")
		}
		let magic = try changed("<?php\nclass A { function ru^n($a, $b) {} }\n", to: "$b, $a", [
			"m.php": "<?php\nclass M { function __call($n, $a) { return $this->{'x' . $n}($a); } }\n",
			"u.php": "<?php\nfunction t($x) { $x->run(3, 4); }\n",
		])
		XCTAssertNil(magic["u.php"])
		let arity = try changed("<?php\nclass A { function ru^n($a, $b) {} }\n", to: "$b, $a", [
			"u.php": "<?php\nfunction t($x) { $x->run(3); $x->run(3, 4); }\n",
		])
		XCTAssertEqual(arity["u.php"], "<?php\nfunction t($x) { $x->run(3); $x->run(4, 3); }\n")
	}

	func testNeonCallsAndComments() throws {
		let neon = try changed("<?php\nnamespace App;\nclass Foo { function __cons^truct($a, $b) {} }\n", to: "$b, $a", [
			"c.neon": "services:\n\t- App\\Foo(1, 'x')\n\tother: App\\Foo(b: 'y', a: 2)\n",
		])
		XCTAssertEqual(neon["c.neon"], "services:\n\t- App\\Foo('x', 1)\n\tother: App\\Foo(b: 'y', a: 2)\n")
		XCTAssertThrowsError(try changed("<?php\nfunction f^oo($a, /* why */ $b) {}\n", to: "$b, $a")) {
			XCTAssertEqual($0 as? PHPChangeSignature.Refusal, .comments, "\($0)")
		}
	}

	func testNeonSetupAndSmartObject() throws {
		let result = try changed("<?php\nnamespace App;\nclass Foo { function ru^n($a, $b) {} }\nclass Bar { function run($a, $b) {} }\n", to: "$b, $a", [
			"c.neon": "services:\n\tfoo:\n\t\tfactory: App\\Foo\n\t\tsetup:\n\t\t\t- run(1, 2)\n\tbar:\n\t\tfactory: App\\Bar\n\t\tsetup:\n\t\t\t- run(1, 2)\n",
		])
		XCTAssertEqual(result["c.neon"], "services:\n\tfoo:\n\t\tfactory: App\\Foo\n\t\tsetup:\n\t\t\t- run(2, 1)\n\tbar:\n\t\tfactory: App\\Bar\n\t\tsetup:\n\t\t\t- run(1, 2)\n")
		let smart = try changed("<?php\nclass A { function ru^n($a, $b) {} }\n", to: "$b, $a", [
			"m.php": "<?php\nnamespace Nette;\ntrait SmartObject { function __call($n, $a) {} }\n",
			"u.php": "<?php\nfunction t($x) { $x->run(3, 4); }\n",
		])
		XCTAssertEqual(smart["u.php"], "<?php\nfunction t($x) { $x->run(4, 3); }\n")
	}

	func testNeonSetupInlineBulletAndUnknownOwner() throws {
		let result = try changed("<?php\nnamespace App;\nclass Foo { function ru^n($a, $b) {} }\n", to: "$b, $a", [
			"c.neon": "services:\n\t- factory: App\\Foo\n\t  setup:\n\t\t- run(1, 2)\n\tx: {factory: App\\Foo, setup: [run(3, 4)]}\n\ty:\n\t\tsetup:\n\t\t\t- run(5, 6)\n",
		])
		XCTAssertEqual(result["c.neon"], "services:\n\t- factory: App\\Foo\n\t  setup:\n\t\t- run(2, 1)\n\tx: {factory: App\\Foo, setup: [run(4, 3)]}\n\ty:\n\t\tsetup:\n\t\t\t- run(6, 5)\n")
		// SmartObject reaches `on…` properties, so such names are not guessed.
		let on = try changed("<?php\nclass A { function onS^ave($a, $b) {} }\n", to: "$b, $a", [
			"m.php": "<?php\nnamespace Nette;\ntrait SmartObject { function __call($n, $a) {} }\n",
			"u.php": "<?php\nfunction t($x) { $x->onSave(3, 4); }\n",
		])
		XCTAssertNil(on["u.php"])
	}

	func testNeonDecoratorAndExtends() throws {
		let result = try changed("<?php\nnamespace App;\nclass Foo { function ru^n($a, $b) {} }\nclass Bar { function run($a, $b) {} }\n", to: "$b, $a", [
			"c.neon": "services:\n\tbase:\n\t\tfactory: App\\Foo\n\tchild:\n\t\textends: base\n\t\tsetup:\n\t\t\t- run(1, 2)\n\tother:\n\t\tfactory: App\\Bar\n\t\tsetup:\n\t\t\t- run(7, 8)\ndecorator:\n\tApp\\Foo:\n\t\tsetup:\n\t\t\t- run(3, 4)\n\tApp\\Bar:\n\t\tsetup:\n\t\t\t- run(5, 6)\n",
		])
		XCTAssertEqual(result["c.neon"], "services:\n\tbase:\n\t\tfactory: App\\Foo\n\tchild:\n\t\textends: base\n\t\tsetup:\n\t\t\t- run(2, 1)\n\tother:\n\t\tfactory: App\\Bar\n\t\tsetup:\n\t\t\t- run(7, 8)\ndecorator:\n\tApp\\Foo:\n\t\tsetup:\n\t\t\t- run(4, 3)\n\tApp\\Bar:\n\t\tsetup:\n\t\t\t- run(5, 6)\n")
	}

	func testForwardingCallAndFactoryOwners() throws {
		let u = "<?php\nfunction t($x) { $x->run(3, 4); }\n"
		let forwards = try changed("<?php\nclass A { function ru^n($a, $b) {} }\n", to: "$b, $a", [
			"m.php": "<?php\nclass P { function __call($name, $args) { return call_user_func_array([$this->inner, $name], $args); } }\n",
			"u.php": u,
		])
		XCTAssertEqual(forwards["u.php"], "<?php\nfunction t($x) { $x->run(4, 3); }\n")
		let renames = try changed("<?php\nclass A { function ru^n($a, $b) {} }\n", to: "$b, $a", [
			"m.php": "<?php\nclass P { function __call($name, $args) { return $this->{'do' . $name}($args); } }\n",
			"u.php": u,
		])
		XCTAssertNil(renames["u.php"])
		let result = try changed("<?php\nnamespace App;\nclass Foo { function ru^n($a, $b) {} }\nclass Bar { function run($a, $b) {} }\nclass Maker { function create(): Foo {} }\ninterface IFactory { function create(): Foo; }\n", to: "$b, $a", [
			"c.neon": "services:\n\tmaker: App\\Maker\n\ta:\n\t\tfactory: @maker::create\n\t\tsetup:\n\t\t\t- run(1, 2)\n\tb:\n\t\tfactory: App\\IFactory\n\t\tsetup:\n\t\t\t- run(3, 4)\n\tc:\n\t\tfactory: App\\Bar\n\t\tsetup:\n\t\t\t- run(5, 6)\n",
		])
		XCTAssertEqual(result["c.neon"], "services:\n\tmaker: App\\Maker\n\ta:\n\t\tfactory: @maker::create\n\t\tsetup:\n\t\t\t- run(2, 1)\n\tb:\n\t\tfactory: App\\IFactory\n\t\tsetup:\n\t\t\t- run(4, 3)\n\tc:\n\t\tfactory: App\\Bar\n\t\tsetup:\n\t\t\t- run(5, 6)\n")
	}

	func testCallsInTraits() throws {
		let shared = "<?php trait T { function t() { $this->load(1, 2); } }", main = "<?php class U { use T; private function lo^ad($a, $b) {} }"
		XCTAssertEqual(try changed(main, to: "$b", ["t.php": shared])["t.php"], "<?php trait T { function t() { $this->load(2); } }")
		XCTAssertNil(try changed(main, to: "$b", ["t.php": shared, "v.php": "<?php class V { use T; function load($a, $b) {} }"])["t.php"])
	}
}
