import XCTest
@testable import MinorIDE

final class PHPParserTests: XCTestCase {
	private static func parse(_ source: String) -> PHPSyntaxTree {
		PHPParser.parse(Array(source.utf8))
	}

	/// `kind(child child)`. Leaves that carry a name show their text.
	private static func dump(_ tree: PHPSyntaxTree, _ index: Int = 0) -> String {
		let kind = tree.nodes[index].kind
		if [.name, .variable, .literal].contains(kind) { return "'\(tree.text(of: index))'" }
		let children = tree.children(of: index).map { dump(tree, $0) }
		return children.isEmpty ? "\(kind)" : "\(kind)(\(children.joined(separator: " ")))"
	}

	private func assertTrees(_ cases: [(String, String)], file: StaticString = #filePath, line: UInt = #line) {
		for (source, want) in cases {
			let tree = Self.parse("<?php " + source)
			XCTAssertEqual(tree.diagnostics, [], source, file: file, line: line)
			XCTAssertEqual(Self.dump(tree), "file(\(want))", source, file: file, line: line)
		}
	}

	func testDeclarations() {
		assertTrees([
			("namespace A\\B; use X\\{Y, function z as w};",
			 "namespace('A\\B') useDeclaration(useClause('X' useClause('Y') useClause('z' 'w')))"),
			("function &f(?A $a, B|(C&D) &...$b = [1, 2]): static {}",
			 "function('f' parameterList(parameter(nullableType(namedType) '$a') parameter(unionType(namedType intersectionType(namedType namedType)) '$b' arrayLiteral(arrayElement('1') arrayElement('2')))) returnType(namedType) block)"),
			("#[A(x: 1)] final class C extends B implements I, J { use T; const int X = 1; }",
			 "classDeclaration(attributeGroup(attribute('A' argumentList(argument('x' '1')))) 'C' extendsClause('B') implementsClause('I' 'J') classBody(traitUse('T') classConst(namedType constElement('X' '1'))))"),
			("class C { public private(set) string $a = 'x' { get => $this->a; set(string $v) { } } }",
			 "classDeclaration('C' classBody(property(namedType propertyElement('$a' ''x'') propertyHook('get' propertyFetch('$this' 'a')) propertyHook('set' parameterList(parameter(namedType '$v')) block))))"),
			("enum E: string { case A = 'a'; public function f() {} }",
			 "enumDeclaration('E' namedType classBody(enumCase('A' ''a'') method('f' parameterList block)))"),
		])
	}

	func testStatements() {
		assertTrees([
			("if ($a): elseif ($b): else: endif;", "ifStatement('$a' elseIfClause('$b') elseClause)"),
			("if ($a) {} else if ($b) ; else return;", "ifStatement('$a' block elseIfClause('$b' emptyStatement) elseClause(returnStatement))"),
			("foreach ($a as $k => &$v) continue;", "foreachStatement('$a' '$k' unary('$v') continueStatement)"),
			("declare(strict_types=1);", "declare(constElement('strict_types' '1'))"),
			("switch ($a) { case 1: break; default: }", "switchStatement('$a' caseClause('1' breakStatement) defaultClause)"),
			("try {} catch (A|B $e) {} finally {}",
			 "tryStatement(block catchClause(unionType(namedType namedType) '$e' block) finallyClause(block))"),
			("$f = function (): int { for ($i = 0; $i < 1; $i++) {} };",
			 "expressionStatement(assignment('$f' closure(parameterList returnType(namedType) block(forStatement(assignment('$i' '0') binary('$i' '1') postfix('$i') block)))))"),
			("$o = new class(1) implements A, B {};", "expressionStatement(assignment('$o' newExpression(anonymousClass(argumentList('1') implementsClause('A' 'B') classBody))))")
		])
		let html = Self.parse("<ul><?php foreach ($a as $b): ?><li><?= $b ?></li><?php endforeach ?></ul>")
		XCTAssertEqual(html.diagnostics, [])
		XCTAssertEqual(Self.dump(html), "file(inlineHTML foreachStatement('$a' '$b' inlineHTML echo('$b') inlineHTML) inlineHTML)")
	}

	func testInterpolation() {
		assertExpressions([
			(#""a $b c" . 'd $e' . "\$f {g}""#, #"binary(interpolatedString('$b') ''d $e'' '"\$f {g}"')"#),
			(#""$a[0]$a[-1]$a[k]$a[$i][1] $o->p->q $o?->p->""#,
			 "interpolatedString(arrayAccess('$a' '0') arrayAccess('$a' '-1') arrayAccess('$a' 'k') arrayAccess('$a' '$i') propertyFetch('$o' 'p') propertyFetch('$o' 'p'))"),
			(#""{$a["b {$c}"]->d()} ${e} ${f['g']} ${$h . 'i'}""#,
			 "interpolatedString(methodCall(arrayAccess('$a' interpolatedString('$c')) 'd' argumentList) dynamicVariable('e') " +
			 "arrayAccess(dynamicVariable('f') ''g'') dynamicVariable(binary('$h' ''i'')))"),
			("`ls $dir`", "interpolatedString('$dir')"),
			("<<<A\n  x \\\n  {$y}\n  A . <<<'B'\n$z\nB\n", "binary(interpolatedString('$y') '<<<'B'\n$z\nB')"),
		])
		for source in [#""$a[b c]"; f();"#, #""$a["; f();"#, #""{$a b}"; f();"#] {
			let tree = Self.parse("<?php " + source)
			XCTAssertFalse(tree.diagnostics.isEmpty, source)
			XCTAssertEqual(tree.children(of: 0).map { tree.nodes[$0].kind }, [.expressionStatement, .expressionStatement], source)
		}
	}

	func testPrecedence() {
		assertExpressions([
			("$a . $b . 1 + 2 * 3", "binary('$a' '$b' binary('1' binary('2' '3')))"),
			("-$a ** 2 ** 3", "unary(binary('$a' binary('2' '3')))"),
			("!$a instanceof A\\B && $b = 1 or die", "binary(binary(unary(binary('$a' 'A\\B')) assignment('$b' '1')) 'die')"),
			("$a ??= $b ?: $c ? 1 : $d ?? 2", "assignment('$a' ternary(ternary('$b' '$c') '1' binary('$d' '2')))"),
			("$a <= 0. . 'x'", "binary('$a' binary('0.' ''x''))"),
			("(int) $x |> trim(...)", "binary(cast('$x') call('trim' argumentList(argument)))"),
		])
	}

	func testExpressions() {
		assertExpressions([
			("$a?->b->c(d: 1, ...$e)[0]{'x'}",
			 "arrayAccess(arrayAccess(methodCall(propertyFetch('$a' 'b') 'c' argumentList(argument('d' '1') argument('$e'))) '0') ''x'')"),
			("A::class . static::$b[] . $c::{'d'}() . parent::E",
			 "binary(classConstFetch('A' 'class') arrayAccess(staticPropertyFetch('static' '$b')) staticCall('$c' ''d'' argumentList) classConstFetch('parent' 'E'))"),
			("new $a->b(1)->c()", "methodCall(newExpression(propertyFetch('$a' 'b') argumentList('1')) 'c' argumentList)"),
			("[, $a, 'k' => &$b, ...$c] = list($$d, ${'e'}) = array()",
			 "assignment(arrayLiteral(arrayElement arrayElement('$a') arrayElement(''k'' unary('$b')) arrayElement('$c')) " +
			 "assignment(listExpression(arrayElement(dynamicVariable('$d')) arrayElement(dynamicVariable(''e''))) arrayLiteral))"),
			("#[A] static fn &(int ...$x): int => $x[0] + 1",
			 "arrowFunction(attributeGroup(attribute('A')) parameterList(parameter(namedType '$x')) returnType(namedType) binary(arrayAccess('$x' '0') '1'))"),
			("function () use ($a, &$b) { yield $a => $b; yield from c(); }",
			 "closure(parameterList closureUse('$a' unary('$b')) block(expressionStatement(yieldExpression('$a' '$b')) expressionStatement(yieldExpression(call('c' argumentList)))))"),
			("match (true) { $a, $b, => 1, default => throw new E }",
			 "matchExpression('true' matchArm('$a' '$b' '1') matchArm(throwExpression(newExpression('E'))))"),
			("clone($a)->b . clone($a, []) . include 'f' . 'g'",
			 "binary(cloneExpression(propertyFetch(parenthesized('$a') 'b')) cloneExpression(argumentList('$a' arrayLiteral)) unary(binary(''f'' ''g'')))"),
		])
	}

	private func assertExpressions(_ cases: [(String, String)], file: StaticString = #filePath, line: UInt = #line) {
		assertTrees(cases.map { ($0.0 + ";", "expressionStatement(\($0.1))") }, file: file, line: line)
	}

	/// Broken code reports where it broke and keeps what follows.
	func testRecovery() {
		let cases: [(String, [PHPNodeKind])] = [
			("$a = 1\nif ($b) {}", [.expressionStatement, .ifStatement]),
			("foo($a;\n$b = 2;", [.expressionStatement, .expressionStatement]),
			("} $a;", [.error, .expressionStatement]),
			("if ($a $b) {} $c = [1 2]; $d = ;", [.ifStatement, .expressionStatement, .expressionStatement]),
			("class A { function f() { $x = 1; public function g() {} }", [.classDeclaration]),
			("class A { function f() {}\nclass B {}", [.classDeclaration, .classDeclaration]),
		]
		for (source, kinds) in cases {
			let tree = Self.parse("<?php " + source)
			XCTAssertFalse(tree.diagnostics.isEmpty, source)
			XCTAssertEqual(tree.children(of: 0).map { tree.nodes[$0].kind }, kinds, source)
		}
		let methods = Self.parse("<?php class A { function f() { public function g() {} }")
		XCTAssertEqual(methods.nodes.filter { $0.kind == .method }.count, 2)
	}

	func testUnterminatedStringAndComment() {
		for source in ["$a = 'abc", "$a = \"abc\\", "$a = <<<X\nabc"] {
			XCTAssertEqual(Self.parse("<?php " + source).diagnostics.map(\.code), [.unterminatedString], source)
		}
		XCTAssertEqual(Self.parse("<?php /* abc").diagnostics.map(\.code), [.unterminatedComment])
		XCTAssertEqual(Self.parse("<?php $a = <<<X\nabc\nX").diagnostics, [])
	}

	func testDeepNestingStaysOnASmallStack() {
		let sources = ["if (1) ", "{", "function f($a { x(", "new class(", "(", "? ", "#[A] ", "[", "!", "$", "$a = ", "fn() => ", "match(", "clone(",
		               "function () { ", "#[A(", "fn($a = ", "#[A(function () { ", "x(function () { if (1) ", "new class { public $x { get => ", "[match(1) { 1 => function () { ", "new class { function f($a = ", "(int) ", "$a ? ", "x(a: ", "\"{$a[", "\"${", "\"{$a}"]
			.map { "<?php " + String(repeating: $0, count: 20_000) }
		let done = expectation(description: "parsed")
		let thread = Thread {
			for source in sources { _ = Self.parse(source) }
			done.fulfill()
		}
		thread.stackSize = 512 * 1024
		thread.start()
		wait(for: [done], timeout: 30)
	}

	func testTimeLimit() {
		let tree = PHPParser.parse(Array(("<?php " + String(repeating: "$a;", count: 5000)).utf8), timeLimit: .zero)
		XCTAssertEqual(tree.diagnostics.map(\.code), [.timeLimit])
	}

	/// Random damage never traps, and the node links stay a tree inside the token array.
	func testRandomMutations() throws {
		let sample = try String(contentsOfFile: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
			.appendingPathComponent("../HighlightTests/Golden/sample.php").standardized.path, encoding: .utf8)
		let fragments = ["{", "}", "(", ")", "[", "]", ";", ":", "?", "|", "&", ",", "=", "#[", "?>", "<?php ", "class ", "function ",
		                 "if ", "else ", "use ", "public ", "fn ", "=> ", "$a", "A", " ",
		                 "\"", "{$", "${", "<<<X\n", "\nX", "new ", "match", "yield ", "->", "::", "$", "...", "function", "clone ", ". ", "** "]
		var rng = SystemRandomNumberGenerator()
		for _ in 0..<1500 {
			var text = Array(sample.utf8)
			for _ in 0..<Int.random(in: 1...12, using: &rng) {
				let at = Int.random(in: 0..<text.count, using: &rng)
				if Bool.random(using: &rng) {
					text.insert(contentsOf: Array((fragments.randomElement(using: &rng) ?? ";").utf8), at: at)
				} else {
					text.removeSubrange(at..<min(text.count, at + Int.random(in: 1...40, using: &rng)))
				}
				if text.isEmpty { break }
			}
			let tree = PHPParser.parse(text)
			var seen = 0
			var stack = [0]
			while let index = stack.popLast(), seen <= tree.nodes.count {
				seen += 1
				let node = tree.nodes[index]
				XCTAssertTrue(node.firstToken <= node.endToken && Int(node.endToken) <= tree.tokens.count)
				stack.append(contentsOf: tree.children(of: index))
			}
			XCTAssertEqual(seen, tree.nodes.count, String(decoding: text, as: UTF8.self))
		}
	}
}
