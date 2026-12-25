import XCTest
@testable import MinorIDE

final class LatteBlocksTests: XCTestCase {
	private var files = [
		"vendor/latte/latte/src/Latte/Essential/CoreExtension.php": "<?php namespace Latte\\Essential; class CoreExtension extends \\Latte\\Extension { function getFilters(): array { return ['newest' => 1]; } }",
		"vendor/latte/latte/src/Latte/Essential/Filters.php": "<?php namespace Latte\\Essential; class Filters { function truncate($s, $length) {} }",
		"vendor/composer/installed.json": "{\"packages\": [{\"name\": \"nette/forms\", \"require\": {\"latte/latte\": \"^3\"}}, {\"name\": \"psr/log\"}]}",
		"app/Filters.php": """
		<?php namespace App; class Filters { static function money($a) {} function dash($a) {} function run($a) {} }
		class Extension extends \\Latte\\Extension { function getFilters(): array { return ['shout' => strtoupper(...), 'dash' => [new Filters, 'dash']]; } }
		class Parameters { #[\\Latte\\Attributes\\TemplateFilter] function big($a) {} }
		""",
		"app/BasePresenter.php": """
		<?php namespace App; class BasePresenter { function beforeRender() {
			$tmp = $this->getTemplate(); $filters = new Filters;
			$tmp->addFilter('money', [Filters::class, 'money']); $tmp->addFilter('run', $filters->run(...)); $tmp->addFilter('local', fn($a) => $a);
			$form->addText('a')->addFilter([$this, 'nope']);
		} }
		""",
		"config/common.neon": "services:\n\tlatte.latteFactory:\n\t\tsetup:\n\t\t\t- addFilter(price, App\\Filters::money)\n",
		"app/templates/@layout.latte": "{block head}{/block}{include content}{include nowhere}",
		"app/templates/Home/default.latte": "",
		"app/templates/Home/row.latte": "{define cell}{/define}",
		"app/templates/Home/alone.latte": "{define lost}{/define}",
		"app/templates/Home/child.latte": "{block content}<b n:block=side>x</b>{/block}",
		"app/templates/blocks.latte": "{define card, $a}{/define}{include given}",
	]
	private let page = "app/templates/Home/default.latte"

	private var filters: LatteFilters {
		let sources = files.mapValues { Array($0.utf8) }, index = PHPIndex()
		for (path, source) in sources where path.hasSuffix(".php") { index.update(path, source: source) }
		return LatteFilters(owners: LatteOwners(navigation: LatteNavigation(files: Set(files.keys.filter { !$0.hasPrefix("vendor/") }), index: index) { sources[$0] }))
	}

	private func problems(_ text: String, in path: String? = nil) -> [String] {
		let source = Array(text.utf8)
		return filters.problems(source: source, path: path ?? page) { $0 == "app/temp/made.latte" }.map {
			XCTAssertEqual(String(decoding: source[$0.range], as: UTF8.self), $0.name)
			return "\($0.kind) \($0.name)"
		}
	}

	private func marked(_ text: String) -> (source: [UInt8], offset: Int) {
		var source = Array(text.utf8)
		let offset = source.firstIndex(of: UInt8(ascii: "^")) ?? 0
		source.remove(at: offset)
		return (source, offset)
	}

	func testMissingFiles() {
		XCTAssertEqual(problems("""
		{layout '../@layout.latte'}{import '../blocks.latte'}{include 'row.latte', a: 1}{include row.latte with blocks}{include file "row.latte"}{sandbox 'row.latte'}
		{include '../../temp/made.latte'}{include $file}{include "$a.latte"}{include 'a' . $b}{include 'a.latte' ?: 'b'}{include '/srv/a.latte'}{include Foo::BAR}
		"""), [])
		XCTAssertEqual(problems("{layout '../layout.latte'}{include 'rows.latte', a: 1}{include 'x.latte' with blocks}{include 'y.latte' $a}{include cell from 'z.latte'}"),
		               ["unknownTemplate ../layout.latte", "unknownTemplate rows.latte", "unknownTemplate x.latte", "unknownTemplate y.latte", "unknownTemplate z.latte"])
		XCTAssertEqual(problems("{layout none}{if is_file($a)}{include 'rows.latte'}{/if}"), [])
		files["app/Loader.php"] = "<?php $latte->setLoader(new Loader);"
		XCTAssertEqual(problems("{include 'rows.latte'}"), [])
	}

	func testMissingBlocks() {
		XCTAssertEqual(problems("{block a}{include parent}{/block}{include a}{include 'a'}{include #a|strip}{define local b, $x}{/define}{include b, 1}<p n:block=\"c\"></p>{include c}{include head}"), [])
		XCTAssertEqual(problems("{include nope}{include block nope, 1}{include lost}{include nope|upper}{include $nope}"),
		               ["unknownBlock nope", "unknownBlock nope", "unknownBlock lost", "unknownBlock nope"])
		XCTAssertEqual(problems("{import '../blocks.latte'}{include card, 1}"), [])
		XCTAssertEqual(problems("{include card, 1}"), ["unknownBlock card"])
		XCTAssertEqual(problems("{include 'row.latte' with blocks}{include cell}{include cell from 'row.latte'}{include card from 'row.latte'}"), ["unknownBlock card"])
		XCTAssertEqual(problems("{ifset nope}{include nope}{/ifset}{embed 'row.latte'}{block x}{include nope}{/block}{/embed}"), [])
		// Its name or another file may be anything.
		XCTAssertEqual(problems("{block \"a-$b\"}{/block}{include nope}"), [])
		XCTAssertEqual(problems("{import $file}{include nope}"), [])
		// A layout gets the blocks of all templates.
		XCTAssertEqual(problems(files["app/templates/@layout.latte"] ?? "", in: "app/templates/@layout.latte"), ["unknownBlock nowhere"])
	}

	func testMissingFilters() {
		XCTAssertEqual(problems("{$a|money|run:2|local}{$a|shout|dash|big|price|newest}{$a|truncate:10|noescape}{block a|strip}{/block}{if $a | FLAG}{/if}{$a || b}"), [])
		XCTAssertEqual(problems("{$a|moeny:2|upper}{($a|nope)}{include 'row.latte'|nope}"), ["unknownFilter moeny", "unknownFilter nope"])
		// Filters of a grid are something else, whatever they return.
		files["app/Grid.php"] = "<?php class Grid { function getFilters() { return $this->filters; } } class Users extends Grid { function getFilters() { return ['nope' => 1]; } }"
		XCTAssertEqual(problems("{$a|nope}"), ["unknownFilter nope"])
		let base = files
		for code in ["$latte->addFilterLoader($a);", "$latte->addFilter($name, $a);"] {
			files["app/More.php"] = "<?php \(code)"
			XCTAssertEqual(problems("{$a|moeny}"), [], code)
		}
		files = base
		files["vendor/composer/installed.json"] = "{\"packages\": [{\"name\": \"some/extras\", \"require\": {\"latte/latte\": \"^3\"}}]}"
		XCTAssertEqual(problems("{$a|moeny}"), [])
	}

	func testFiltersLeadToTheirFunctions() {
		func found(_ text: String) -> [String] {
			let (source, offset) = marked(text)
			return filters.definitions(at: offset, source: source).map {
				LatteNavigation.name($0.path) + ":" + String(decoding: Array((files[$0.path] ?? "").utf8)[Int($0.symbol.nameRange.lowerBound)..<Int($0.symbol.nameRange.upperBound)], as: UTF8.self)
			}
		}
		XCTAssertEqual(found("{$a|mon^ey:2}"), ["Filters.php:money"])
		XCTAssertEqual(found("{$a|upper|run^}"), ["Filters.php:run"])
		XCTAssertEqual(found("{$a|loc^al}"), ["BasePresenter.php:local"])
		XCTAssertEqual(found("{$a|da^sh}"), ["Filters.php:dash"])
		XCTAssertEqual(found("{$a|b^ig}"), ["Filters.php:big"])
		XCTAssertEqual(found("{$a|pri^ce}"), ["Filters.php:money"])
		XCTAssertEqual(found("{$a|trun^cate:2}"), ["Filters.php:truncate"])
		XCTAssertEqual(found("{$a||mon^ey}"), [])
		XCTAssertEqual(found("a|mon^ey"), [])
		XCTAssertEqual(filters.proposals().map(\.label), ["big", "dash", "local", "money", "price", "run", "shout"])
		XCTAssertEqual(filters.proposals().first { $0.label == "money" }?.detail, "Filters::money()")
	}

	func testProposals() {
		func proposed(_ text: String) -> [String]? {
			let (source, offset) = marked(text)
			return LatteBlocks(navigation: filters.owners.navigation).proposals(at: offset, source: source, path: page)?.items.map(\.insertText)
		}
		XCTAssertEqual(proposed("{define mine}{/define}{include ^}"), ["mine", "head", "'../@layout.latte'", "'alone.latte'", "'child.latte'", "'row.latte'", "'../blocks.latte'"])
		XCTAssertEqual(proposed("{layout '../^'}"), ["@layout.latte", "blocks.latte"])
		XCTAssertEqual(proposed("{include 'ro^'}")?.contains("row.latte"), true)
		XCTAssertEqual(proposed("{include cell from '^'}")?.first, "../@layout.latte")
		XCTAssertNil(proposed("{include 'row.latte', ^}"))
		XCTAssertNil(proposed("{$a^}"))
		XCTAssertTrue(LatteBlocks.isInFileName(Array("\t{include '../ro".utf8)))
		XCTAssertFalse(LatteBlocks.isInFileName(Array("{include 'a', 'ro".utf8)))
	}
}
