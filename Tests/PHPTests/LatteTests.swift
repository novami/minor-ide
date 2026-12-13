import XCTest
@testable import MinorIDE

final class LatteTemplateTests: XCTestCase {
	private func problem(_ source: String) -> String? {
		LatteTemplate(source: Array(source.utf8)).problem.map { "\($0.code)" }
	}

	func testPairedTags() {
		let valid = """
		{* {if} *}
		{layout '../@layout.latte'}
		{block content}
			<p n:if="$a" n:class="$b ? '{x'">{$a['}']} {foo()} {= 1} {_'x'}</p>
			{foreach $items as $item}{first}a{/first}{sep}, {/}{else}none{/foreach}
			{label name /}{include other, x: ['}' => 1] /* } */}
			<script>if (a) { b(); } var c = {};</script>
			{syntax off}{if}{/syntax}
			<style n:syntax="off">a {color: red}</style>
			{custom}{/custom}{if $a}b{/if $a}
		{/block}
		{block tail}
		"""
		XCTAssertNil(problem(valid))
		XCTAssertEqual(problem("{if $a}x"), "unclosed(\"if\")")
		XCTAssertEqual(problem("{block a}{block b}{/block}{if 1}{/if}{/block}{/block}"), "unopened(\"block\")")
		XCTAssertEqual(problem("{foreach $a as $b}{/if}"), "mismatched(found: \"if\", expected: \"foreach\")")
		XCTAssertEqual(problem("a {/}"), "unopened(\"\")")
		XCTAssertEqual(problem("{$a"), "unterminatedTag")
		XCTAssertEqual(problem("{* a"), "unterminatedComment")
		XCTAssertEqual(problem("{define x}{block y}"), "unclosed(\"block\")")
		// No brace of its own before "/syntax}": the reader must not go back.
		XCTAssertNil(problem("{syntax off}/syntax}"))
		XCTAssertNil(problem("{syntax double}/syntax}"))
	}
}

final class LatteNavigationTests: XCTestCase {
	private let files = [
		"app/Presentation/@layout.latte": "{include content}\n{define menu}{/define}",
		"app/Presentation/BasePresenter.php": "<?php namespace App\\Presentation; class BasePresenter { function handleLogout() {} }",
		"app/Presentation/Product/ProductPresenter.php": """
		<?php namespace App\\Presentation\\Product;
		class ProductPresenter extends \\App\\Presentation\\BasePresenter {
			function actionShow($id) {}
			function renderShow() {}
			function renderDefault() {}
		}
		""",
		"app/Presentation/Product/show.latte": "",
		"app/Presentation/Product/edit.latte": "",
		"app/Presentation/Admin/Product/ProductPresenter.php": """
		<?php namespace App\\Presentation\\Admin\\Product; class ProductPresenter { function renderShow() {} }
		""",
		"old/presenters/HomePresenter.php": "<?php class HomePresenter { function renderDefault() {} }",
		"old/templates/Home/default.latte": "",
		"app/Components/MenuControl.php": "<?php class MenuControl { function handlePick() {} }",
		"app/Components/MenuControl.latte": "",
	]

	private var navigation: LatteNavigation {
		let sources = files.mapValues { Array($0.utf8) }
		let index = PHPIndex()
		for (path, source) in sources where path.hasSuffix(".php") { index.update(path, source: source) }
		return LatteNavigation(files: Set(files.keys), index: index) { sources[$0] }
	}

	/// Targets as `file:text` of what is at `^`.
	private func found(_ template: String, in path: String = "app/Presentation/Product/show.latte") -> [String] {
		var source = Array(template.utf8)
		guard let offset = source.firstIndex(of: UInt8(ascii: "^")) else { return [] }
		source.remove(at: offset)
		return describe(navigation.definitions(at: offset, source: source, path: path), current: path, source: source)
	}

	private func describe(_ targets: [LatteNavigation.Target], current: String = "", source: [UInt8] = []) -> [String] {
		targets.map { target in
			let text = target.path == current ? source : Array((files[target.path] ?? "").utf8)
			let name = String(decoding: text[target.range], as: UTF8.self)
			return String(target.path.split(separator: "/").suffix(2).joined(separator: "/")) + (name.isEmpty ? "" : ":" + name)
		}
	}

	func testFilesAndBlocks() {
		XCTAssertEqual(found("{layout '../@lay^out.latte'}"), ["Presentation/@layout.latte"])
		XCTAssertEqual(found("{include ../@layout.latte^}"), ["Presentation/@layout.latte"])
		XCTAssertEqual(found("{include 'missing^.latte'}"), [])
		XCTAssertEqual(found("{include #ro^w} {define row}{/define}"), ["Product/show.latte:row"])
		XCTAssertEqual(found("{layout '../@layout.latte'}{include me^nu}"), ["Presentation/@layout.latte:menu"])
		XCTAssertEqual(found("{include menu from '../@layout.la^tte'}"), ["Presentation/@layout.latte"])
		XCTAssertEqual(found("{include me^nu from '../@layout.latte'}"), ["Presentation/@layout.latte:menu"])
	}

	/// The broken links of a template as `kind:text`.
	private func broken(_ template: String, in path: String = "app/Presentation/Product/show.latte") -> [String] {
		let source = Array(template.utf8)
		return navigation.brokenLinks(source: source, path: path).map {
			"\($0.kind):" + String(decoding: source[$0.range], as: UTF8.self)
		}
	}

	func testBrokenLinks() {
		XCTAssertEqual(broken("<a n:href=\"show $id\">{link edit}{link Product:default}{plink :Admin:Product:show}{link logout!}"), [])
		XCTAssertEqual(broken("{link $x}{link this}{link Product:$a}{link menu-pick!}{link //Product:show}"), [])
		XCTAssertEqual(broken("{link Missing:show}"), ["unknownPresenter:Missing:show"])
		XCTAssertEqual(broken("<a n:href=\"nope\">"), ["unknownAction:nope"])
		XCTAssertEqual(broken("{link Product:nope}"), ["unknownAction:Product:nope"])
		XCTAssertEqual(broken("{link nope!}"), ["unknownSignal:nope!"])
		// A control has no actions, and a template of no presenter no links to judge.
		XCTAssertEqual(broken("{link pick!}{link nope}", in: "app/Components/MenuControl.latte"), [])
		XCTAssertEqual(broken("{link nope!}", in: "app/Components/MenuControl.latte"), ["unknownSignal:nope!"])
		XCTAssertEqual(broken("{link nope}", in: "app/Presentation/@layout.latte"), [])
	}

	func testLinks() {
		XCTAssertEqual(found("<a n:href=\"sh^ow $id\">"), ["Product/ProductPresenter.php:actionShow", "Product/ProductPresenter.php:renderShow"])
		XCTAssertEqual(found("{link Product:^}"), ["Product/ProductPresenter.php:renderDefault"])
		XCTAssertEqual(found("{plink :Admin:Product:show^}"), ["Product/ProductPresenter.php:renderShow"])
		XCTAssertEqual(found("<a n:href=\"log^out!\">"), ["Presentation/BasePresenter.php:handleLogout"])
		XCTAssertEqual(found("{link ed^it}"), ["Product/edit.latte"])
		XCTAssertEqual(found("{link pi^ck!}", in: "app/Components/MenuControl.latte"), ["Components/MenuControl.php:handlePick"])
		XCTAssertEqual(found("<a n:href=\"$li^nk\">"), [])
	}

	func testPresenterAndTemplate() {
		let navigation = navigation
		func counterparts(_ path: String, at needle: String = "") -> [String] {
			let source = Array((files[path] ?? "").utf8)
			let offset = needle.isEmpty ? 0 : files[path].flatMap { text in
				text.range(of: needle).map { text[..<$0.lowerBound].utf8.count }
			} ?? 0
			return describe(navigation.counterparts(at: offset, source: source, path: path))
		}
		let presenter = "app/Presentation/Product/ProductPresenter.php"
		XCTAssertEqual(counterparts(presenter, at: "renderShow"), ["Product/show.latte"])
		XCTAssertEqual(counterparts(presenter), ["Product/edit.latte", "Product/show.latte"])
		XCTAssertEqual(counterparts("app/Presentation/Product/show.latte"),
		               ["Product/ProductPresenter.php:actionShow", "Product/ProductPresenter.php:renderShow"])
		XCTAssertEqual(counterparts("old/templates/Home/default.latte"), ["presenters/HomePresenter.php:renderDefault"])
		XCTAssertEqual(counterparts("old/presenters/HomePresenter.php"), ["Home/default.latte"])
		XCTAssertEqual(counterparts("app/Components/MenuControl.php"), ["Components/MenuControl.latte"])
	}
}
