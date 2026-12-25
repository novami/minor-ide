import XCTest
@testable import MinorIDE

final class PHPCallHierarchyTests: XCTestCase {
	private let files = [
		"repo.php": """
		<?php namespace App;
		interface Storage { function save(); }
		class Base implements Storage { function __construct() {} function save() { $this->log(); } private function log() { trim(''); } }
		class Repo extends Base { function save() { parent::save(); $f = function () { helper(); helper(); }; $x->run(); } }
		class Other extends Base { function go() { $this->save(); } }
		function helper() {}
		""",
		"use.php": """
		<?php namespace App;
		class Page {
			function render(Repo $repo) { $repo->save(); $repo->save(); }
			function store(Storage $storage) { $storage->save(); }
			function guess($any) { $any->save(); }
			function make() { return new Repo(); }
		}
		$object = new class { function inner() { helper(); } };
		helper();
		""",
	]

	private lazy var index: PHPIndex = {
		let index = PHPIndex()
		for (path, text) in files { index.update(path, source: Array(text.utf8)) }
		return index
	}()

	private var hierarchy: PHPCallHierarchy {
		PHPCallHierarchy(index: index) { [files] in files[$0].map { Array($0.utf8) } }
	}

	private func item(_ path: String, _ text: String) throws -> PHPCallHierarchy.Item {
		let source = try XCTUnwrap(files[path])
		let range = try XCTUnwrap(source.range(of: text))
		return try XCTUnwrap(hierarchy.item(at: source.utf8.distance(from: source.startIndex, to: range.upperBound), source: Array(source.utf8), path: path))
	}

	private func names(_ items: [PHPCallHierarchy.Item]) -> [String] {
		items.map { ($0.type.map { $0 + ":" } ?? "") + $0.name + ($0.calls.count > 1 ? " \($0.calls.count)" : "") + ($0.isCertain ? "" : "?") }
	}

	private func callers(_ path: String, _ text: String) throws -> [String] {
		names(hierarchy.callers(of: try item(path, text), files: Array(files.keys)))
	}

	func testCallersOfAnOverridingMethod() throws {
		// `Other` is no parent of `Repo`, and `parent::save()` never leads back to it.
		XCTAssertEqual(try callers("use.php", "$repo->save"), ["App\\Page:render 2", "App\\Page:store?", "App\\Page:guess?"])
	}

	func testCallersOfTheParentsMethod() throws {
		XCTAssertEqual(try callers("repo.php", "parent::save"), ["App\\Repo:save", "App\\Other:go", "App\\Page:store?", "App\\Page:guess?"])
		XCTAssertEqual(try callers("repo.php", "function log"), ["App\\Base:save"])
	}

	func testCallersOfAFunctionAndAConstructor() throws {
		XCTAssertEqual(try callers("repo.php", "function helper"), ["App\\Repo:save 2", ":inner", "use.php"])
		// Repo has no constructor of its own.
		XCTAssertEqual(try callers("use.php", "new Repo"), ["App\\Page:make"])
	}

	func testCallees() throws {
		let repo = try item("repo.php", "$f = ")
		XCTAssertEqual(repo.name, "save")
		XCTAssertEqual(names(hierarchy.callees(of: repo)), ["App\\Base:save", "App:helper 2", "run?"])
		XCTAssertEqual(names(hierarchy.callees(of: try item("repo.php", "function log"))), ["trim"])
		XCTAssertEqual(names(hierarchy.callees(of: try item("use.php", "function make"))), ["App\\Base:__construct"])
	}

	func testItemIsFoundAgainAfterAnEdit() throws {
		let listed = try item("repo.php", "function helper")
		let moved = PHPCallHierarchy(index: index) { [files] in files[$0].map { Array($0.replacingOccurrences(of: "namespace App;", with: "namespace App;\n\n// moved\n").utf8) } }
		XCTAssertEqual(names(moved.callers(of: listed, files: Array(files.keys))), ["App\\Repo:save 2", ":inner", "use.php"])
	}

	func testCallInATemplate() throws {
		let template = "{templateType App\\Page}\n{varType App\\Repo $repo}\n{$repo->save()}"
		let hierarchy = PHPCallHierarchy(index: index) { [files] in ($0 == "a.latte" ? template : files[$0]).map { Array($0.utf8) } }
		let found = hierarchy.callers(of: try item("use.php", "$repo->save"), files: ["a.latte"])
		XCTAssertEqual(found.first.map(\.kind), .file)
		XCTAssertEqual(found.first?.calls.first.map { String(Array(template.utf8)[Int($0.lowerBound)..<Int($0.upperBound)].map { Character(UnicodeScalar($0)) }) }, "save")
	}

	func testCallersInTraits() throws {
		let files = ["t.php": "<?php trait T { function t() { $this->load(); } }", "u.php": "<?php class U { use T; private function load() {} }"].mapValues { Array($0.utf8) }
		let index = PHPIndex()
		for (path, source) in files { index.update(path, source: source) }
		let hierarchy = PHPCallHierarchy(index: index) { files[$0] }
		let load = try XCTUnwrap(hierarchy.item(at: 46, source: try XCTUnwrap(files["u.php"]), path: "u.php"))
		XCTAssertEqual(names([load]), ["U:load"])
		XCTAssertEqual(names(hierarchy.callers(of: load, files: Array(files.keys))), ["T:t"])
	}
}
