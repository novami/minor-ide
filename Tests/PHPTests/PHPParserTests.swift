import XCTest
@testable import MinorIDE

final class PHPParserTests: XCTestCase {
	private static func parse(_ source: String) -> PHPSyntaxTree {
		PHPParser.parse(Array(source.utf8))
	}

	/// `kind(child child)`; leaves that carry a name show their text.
	private static func dump(_ tree: PHPSyntaxTree, _ index: Int = 0) -> String {
		let kind = tree.nodes[index].kind
		if [.name, .variable, .expression].contains(kind) { return "'\(tree.text(of: index))'" }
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
			 "function('f' parameterList(parameter(nullableType(namedType) '$a') parameter(unionType(namedType intersectionType(namedType namedType)) '$b' '[1, 2]')) returnType(namedType) block)"),
			("#[A(x: 1)] final class C extends B implements I, J { use T; const int X = 1; }",
			 "classDeclaration(attributeGroup(attribute('A' argumentList('1'))) 'C' extendsClause('B') implementsClause('I' 'J') classBody(traitUse('T') classConst(namedType constElement('X' '1'))))"),
			("class C { public private(set) string $a = 'x' { get => $this->a; set(string $v) { } } }",
			 "classDeclaration('C' classBody(property(namedType propertyElement('$a' ''x'') propertyHook('get' '$this->a') propertyHook('set' parameterList(parameter(namedType '$v')) block))))"),
			("enum E: string { case A = 'a'; public function f() {} }",
			 "enumDeclaration('E' namedType classBody(enumCase('A' ''a'') method('f' parameterList block)))"),
		])
	}

	func testStatements() {
		assertTrees([
			("if ($a): elseif ($b): else: endif;", "ifStatement('$a' elseIfClause('$b') elseClause)"),
			("if ($a) {} else if ($b) ; else return;", "ifStatement('$a' block elseIfClause('$b' emptyStatement) elseClause(returnStatement))"),
			("foreach ($a as $k => &$v) continue;", "foreachStatement('$a' '$k' '&$v' continueStatement)"),
			("switch ($a) { case 1: break; default: }", "switchStatement('$a' caseClause('1' breakStatement) defaultClause)"),
			("try {} catch (A|B $e) {} finally {}",
			 "tryStatement(block catchClause(unionType(namedType namedType) '$e' block) finallyClause(block))"),
			("$f = function (): int { for ($i = 0; $i < 1; $i++) {} };",
			 "expressionStatement('$f = function (): int { for ($i = 0; $i < 1; $i++) {} }')"),
			("$o = new class(1) implements A, B {};", "expressionStatement('$o = new class(1) implements A, B {}')")
		])
		let html = Self.parse("<ul><?php foreach ($a as $b): ?><li><?= $b ?></li><?php endforeach ?></ul>")
		XCTAssertEqual(html.diagnostics, [])
		XCTAssertEqual(Self.dump(html), "file(inlineHTML foreachStatement('$a' '$b' inlineHTML echo('$b') inlineHTML) inlineHTML)")
	}

	/// Broken code reports where it broke and keeps what follows.
	func testRecovery() {
		let cases: [(String, [PHPNodeKind])] = [
			("$a = 1\nif ($b) {}", [.expressionStatement, .ifStatement]),
			("foo($a;\n$b = 2;", [.expressionStatement, .expressionStatement]),
			("} $a;", [.error, .expressionStatement]),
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

	func testDeepNestingStaysOnASmallStack() {
		let sources = ["if (1) ", "{", "function f($a { x(", "new class(", "(", "? ", "#[A] "]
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
		                 "if ", "else ", "use ", "public ", "fn ", "=> ", "$a", "A", " "]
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
