import XCTest
@testable import MinorIDE

final class PHPIntroduceTests: XCTestCase {
	/// The selection is marked with `^` and `~`.
	private func introduced(_ kind: PHPIntroduce.Kind, _ marked: String, name: String? = nil, everywhere: Bool = false,
	                        _ others: [String: String] = [:]) throws -> String {
		var bytes = Array(marked.utf8)
		let open = try XCTUnwrap(bytes.firstIndex(of: UInt8(ascii: "^")))
		bytes.remove(at: open)
		let close = try XCTUnwrap(bytes.firstIndex(of: UInt8(ascii: "~")))
		bytes.remove(at: close)
		let index = PHPIndex()
		for (path, source) in others { index.update(path, source: Array(source.utf8)) }
		index.update("main.php", source: bytes)
		let plan = try PHPIntroduce.prepare(kind, source: bytes, selection: open..<close, path: "main.php", index: index)
		var edits = try plan.edits(name: name ?? plan.suggestedName, everywhere: everywhere)
		if let function = plan.function {
			let change = try PHPChangeSignature.prepare(at: function, source: bytes, path: "main.php", index: index, files: ["main.php"]) { _ in nil }
			edits = try plan.edits(name: name ?? plan.suggestedName, with: change).edits["main.php", default: []].map {
				(Int($0.range.lowerBound)..<Int($0.range.upperBound), $0.text)
			}
		}
		for (range, text) in edits.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) {
			bytes.replaceSubrange(range, with: Array(text.utf8))
		}
		XCTAssertTrue(PHPParser.parse(bytes).diagnostics.isEmpty)
		return String(decoding: bytes, as: UTF8.self)
	}

	private func refusal(_ kind: PHPIntroduce.Kind, _ marked: String, name: String? = nil, _ others: [String: String] = [:]) -> PHPIntroduce.Refusal? {
		do { _ = try introduced(kind, marked, name: name, others) } catch { return error as? PHPIntroduce.Refusal }
		return nil
	}

	func testConstantReplacesOneOrAllPlaces() throws {
		let source = "<?php\nclass A\n{\n\tpublic function f($x = 'per page')\n\t{\n\t\t$n['per page'] = ^'per page'~;\n\t\treturn \"{$n['per page']}\" . new class { public $p = 'per page'; };\n\t}\n}\n"
		XCTAssertEqual(try introduced(.constant, source),
			"<?php\nclass A\n{\n\tprivate const PER_PAGE = 'per page';\n\n\tpublic function f($x = 'per page')\n\t{\n\t\t$n['per page'] = self::PER_PAGE;\n\t\treturn \"{$n['per page']}\" . new class { public $p = 'per page'; };\n\t}\n}\n")
		XCTAssertEqual(try introduced(.constant, source, everywhere: true),
			"<?php\nclass A\n{\n\tprivate const PER_PAGE = 'per page';\n\n\tpublic function f($x = self::PER_PAGE)\n\t{\n\t\t$n[self::PER_PAGE] = self::PER_PAGE;\n\t\treturn \"{$n['per page']}\" . new class { public $p = 'per page'; };\n\t}\n}\n")
	}

	func testConstantFollowsTheOthersWithTheirComment() throws {
		XCTAssertEqual(try introduced(.constant, "<?php\nclass A {\n    use T;\n    const X = 1; // one\n    private $a;\n    function f() { return ^[self::X, -2]~; }\n}\n", name: "Y"),
			"<?php\nclass A {\n    use T;\n    const X = 1; // one\n    private const Y = [self::X, -2];\n    private $a;\n    function f() { return self::Y; }\n}\n")
		XCTAssertEqual(try introduced(.constant, "<?php\ninterface I { function f($a = ^5~); }\n", name: "N"),
			"<?php\ninterface I {\n\tconst N = 5;\n function f($a = self::N); }\n")
	}

	func testConstantRefusals() {
		XCTAssertEqual(refusal(.constant, "<?php\nclass A { function f($a) { return ^$a . 'x'~; } }"), .notConstant)
		XCTAssertEqual(refusal(.constant, "<?php\nclass A { function f() { return ^time()~; } }"), .notConstant)
		XCTAssertEqual(refusal(.constant, "<?php\nclass A { function f() { return ^static::B~; } }"), .notConstant)
		XCTAssertEqual(refusal(.constant, "<?php\nclass A { function f() { while (1) { break ^1~; } } }"), .notReplaceable)
		XCTAssertEqual(refusal(.constant, "<?php\nclass A { function f() { ^'strlen'~('a'); } }"), .notReplaceable)
		XCTAssertEqual(refusal(.constant, "<?php\nfunction f() { return ^1~; }"), .notInClass)
		XCTAssertEqual(refusal(.constant, "<?php\ntrait A { function f() { return ^1~; } }"), .noTraitConstants)
		XCTAssertEqual(refusal(.constant, "<?php\nclass A { const B = 2; function f() { return ^1~; } }", name: "B"), .taken)
		XCTAssertEqual(refusal(.constant, "<?php\nclass A extends P { function f() { return ^1~; } }", name: "B", ["P.php": "<?php\nclass P { protected const B = 1; }"]), .taken)
		XCTAssertEqual(refusal(.constant, "<?php\nclass A { function f() { return ^1~; } }", name: "class"), .invalidName)
	}

	func testPropertyWithADefaultOrAssigned() throws {
		XCTAssertEqual(try introduced(.property, "<?php\nclass A\n{\n\tprivate int $a = 1;\n\n\tfunction f()\n\t{\n\t\treturn ^10~;\n\t}\n}\n", name: "$limit"),
			"<?php\nclass A\n{\n\tprivate int $a = 1;\n\tprivate int $limit = 10;\n\n\tfunction f()\n\t{\n\t\treturn $this->limit;\n\t}\n}\n")
		XCTAssertEqual(try introduced(.property, "<?php\nclass A\n{\n\tstatic function f($x)\n\t{\n\t\treturn g(^new Foo($x)~);\n\t}\n}\n"),
			"<?php\nclass A\n{\n\tprivate static Foo $foo;\n\n\tstatic function f($x)\n\t{\n\t\tself::$foo = new Foo($x);\n\t\treturn g(self::$foo);\n\t}\n}\n")
		XCTAssertEqual(try introduced(.property, "<?php\nclass A\n{\n\tprivate $a;\n\tfunction f()\n\t{\n\t\treturn ^10~;\n\t}\n}\n", name: "b"),
			"<?php\nclass A\n{\n\tprivate $a;\n\tprivate $b = 10;\n\tfunction f()\n\t{\n\t\treturn $this->b;\n\t}\n}\n")
	}

	func testPropertyRefusals() {
		XCTAssertEqual(refusal(.property, "<?php\nenum A { function f() { return ^1~; } }"), .noProperties)
		XCTAssertEqual(refusal(.property, "<?php\nreadonly class A { function f() { return ^1~; } }"), .noProperties)
		XCTAssertEqual(refusal(.property, "<?php\nclass A { function f($a = ^1~) {} }"), .notReplaceable)
		XCTAssertEqual(refusal(.property, "<?php\nclass A { function __construct(private int $n) {} function f() { return ^1~; } }", name: "n"), .taken)
		XCTAssertEqual(refusal(.property, "<?php\nclass A { function f() { $this->n = 2; return ^1~; } }", name: "n"), .taken)
		XCTAssertEqual(refusal(.property, "<?php\ntrait T { function f() { return ^1~; } }", name: "n", ["C.php": "<?php\nclass C { use T; public $n; }"]), .taken)
	}

	func testParameterKeepsTheCalls() throws {
		XCTAssertEqual(try introduced(.parameter, "<?php\nfunction f(int $a)\n{\n\treturn $a * ^1.5~;\n}\nf(1);\n", name: "rate"),
			"<?php\nfunction f(int $a, float $rate = 1.5)\n{\n\treturn $a * $rate;\n}\nf(1);\n")
		XCTAssertEqual(try introduced(.parameter, "<?php\nclass A\n{\n\tfunction f()\n\t{\n\t\treturn ^new Clock()~->now();\n\t}\n}\n"),
			"<?php\nclass A\n{\n\tfunction f(?Clock $clock = null)\n\t{\n\t\t$clock ??= new Clock();\n\t\treturn $clock->now();\n\t}\n}\n")
	}

	func testParameterRefusals() {
		XCTAssertEqual(refusal(.parameter, "<?php\necho ^1~;"), .notInFunction)
		XCTAssertEqual(refusal(.parameter, "<?php\nfunction f() { return function () { return ^1~; }; }"), .insideClosure)
		XCTAssertEqual(refusal(.parameter, "<?php\nfunction f($l) { foreach ($l as $i) { echo ^g($i)~ . 'x'; } }"), .loop)
		XCTAssertEqual(refusal(.parameter, "<?php\nfunction f($l) { return ^1~ + $l; }", name: "l"), .taken)
	}

	/// A name the code asks about first is read only where it was.
	func testGuardedNameIsNotReadEarlier() throws {
		XCTAssertEqual(try introduced(.parameter, "<?php\nfunction f()\n{\n\tif (defined('FOO')) {\n\t\techo ^FOO . 'x'~, 1;\n\t}\n}\n", name: "a"),
			"<?php\nfunction f($a = null)\n{\n\tif (defined('FOO')) {\n\t\t$a ??= FOO . 'x';\n\t\techo $a, 1;\n\t}\n}\n")
	}
}
