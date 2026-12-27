import XCTest
@testable import MinorIDE

final class LatteVariablesTests: XCTestCase {
	private let base = [
		"app/presenters/BasePresenter.php": """
		<?php namespace App; abstract class BasePresenter extends \\Nette\\Application\\UI\\Presenter {
			function beforeRender() { $this->template->menu = []; if ($this->getTemplate()->{'product'}) { exit; } }
		}
		""",
		"app/presenters/ProductPresenter.php": """
		<?php namespace App; class ProductPresenter extends BasePresenter {
			function renderShow() { $tpl = $this->template; $tpl->product = $product; $this->getTemplate()->{'items'} = []; $this->template->setParameters(['title' => $this->template->product->title]); }
			function renderList() { $this->template->items = []; $this->template->title = 'x'; $this->template->render(null, ['one' => 1]); }
		}
		""",
		"app/presenters/OrderPresenter.php": """
		<?php namespace App; class OrderPresenter extends \\Nette\\Application\\UI\\Presenter { function renderShow() { $this->template->product = 1; $this->template->title = 'o'; } }
		""",
		"app/Helper.php": "<?php namespace App; class Helper { function fill($template) { $template->product = 1; $template->items = 2; } }",
		"app/templates/@layout.latte": "<title>{$title}</title>{include content}",
		"app/templates/Product/show.latte": "{varType Product $product}<b n:if=\"$product->on\" title=\"{$product->title}\">{=\"a $product '$product' \\$product\"}{='$product'}{Foo::$product}</b>{include 'row.latte'}{include 'box.latte', product: $product}{foreach $items as $item}{$item}{/foreach}",
		"app/templates/Product/row.latte": "{$product->name}",
		"app/templates/Product/box.latte": "{default $product = null}{$product->name}",
		"app/templates/Product/list.latte": "<ul><li n:foreach=\"$items as $item\" n:class=\"$item->x\"><li>{$item}</li></li></ul>{foreach $items as $product}{$product}{/foreach}{foreach $items as $item}{$item} {$key}{/foreach}{$one}",
		"app/templates/Order/show.latte": "{$product}",
	]

	private func variables(_ files: [String: String], _ text: String, in path: String, _ offset: Int) throws -> LatteVariables? {
		let sources = files.mapValues { Array($0.utf8) }, index = PHPIndex(), source = try XCTUnwrap(sources[path])
		for (path, source) in sources where path.hasSuffix(".php") { index.update(path, source: source) }
		let place = try XCTUnwrap(source.firstRange(of: Array(text.utf8)), text)
		return LatteVariables(at: place.lowerBound + offset, source: source, path: path, owners: LatteOwners(navigation: LatteNavigation(files: Set(files.keys), index: index) { sources[$0] }))
	}

	/// The changed files as `folder/file`, with `?` and the count of what is only offered.
	private func renamed(_ text: String, in path: String, _ offset: Int = 1, to name: String = "new", files: [String: String]? = nil) throws -> [String: String] {
		let files = files ?? base, found = try variables(files, text, in: path, offset)?.rename(), rename = try XCTUnwrap(found, text), plan = try rename.plan(to: name)
		var result: [String: String] = [:]
		for (path, ranges) in plan.edits {
			var source = Array((files[path] ?? "").utf8)
			for range in ranges.sorted(by: { $0.lowerBound > $1.lowerBound }) {
				XCTAssertEqual(String(decoding: source[Int(range.lowerBound)..<Int(range.upperBound)], as: UTF8.self), rename.name)
				source.replaceSubrange(Int(range.lowerBound)..<Int(range.upperBound), with: Array(name.utf8))
			}
			result[short(path)] = String(decoding: source, as: UTF8.self)
		}
		for (path, places) in Dictionary(grouping: rename.possible, by: \.path) { result["?" + short(path)] = places.map { "\($0.reason)" }.joined(separator: " ") }
		return result
	}

	private func short(_ path: String) -> String { path.split(separator: "/").suffix(2).joined(separator: "/") }

	func testFromEveryPlace() throws {
		let expected = try renamed("$product->on", in: "app/templates/Product/show.latte")
		XCTAssertEqual(Set(expected.keys), ["presenters/BasePresenter.php", "presenters/ProductPresenter.php", "Product/show.latte", "Product/row.latte", "?app/Helper.php"])
		XCTAssertEqual(expected["Product/row.latte"], "{$new->name}")
		// What the other file calls it stays, text in single quotes and properties too.
		XCTAssertEqual(expected["Product/show.latte"], base["app/templates/Product/show.latte"]?
			.replacing("$product->", with: "$new->").replacing("Product $product", with: "Product $new").replacing("a $product '$product'", with: "a $new '$new'").replacing(": $product", with: ": $new"))
		XCTAssertEqual(expected["presenters/ProductPresenter.php"], base["app/presenters/ProductPresenter.php"]?.replacing("$tpl->product", with: "$tpl->new").replacing("template->product->", with: "template->new->"))
		XCTAssertEqual(expected["presenters/BasePresenter.php"]?.contains("{'new'}"), true)
		XCTAssertEqual(try renamed("$product->name", in: "app/templates/Product/row.latte"), expected)
		XCTAssertEqual(try renamed("tpl->product", in: "app/presenters/ProductPresenter.php", 7), expected)
		XCTAssertEqual(try renamed("{'product'}", in: "app/presenters/BasePresenter.php", 4), expected)
	}

	func testActionsHaveTheirOwn() throws {
		XCTAssertEqual(try renamed("'items'", in: "app/presenters/ProductPresenter.php", 3).keys.sorted(), ["?app/Helper.php", "Product/show.latte", "presenters/ProductPresenter.php"])
		XCTAssertEqual(try renamed("$product", in: "app/templates/Order/show.latte").keys.sorted(), ["?app/Helper.php", "Order/show.latte", "presenters/OrderPresenter.php"])
		// A layout shows all actions.
		let title = try renamed("$title", in: "app/templates/@layout.latte")
		XCTAssertEqual(title, ["templates/@layout.latte": "<title>{$new}</title>{include content}", "?presenters/ProductPresenter.php": "elsewhere elsewhere", "?presenters/OrderPresenter.php": "elsewhere"])
		XCTAssertEqual(try renamed("'title'", in: "app/presenters/ProductPresenter.php", 3)["?templates/@layout.latte"], "elsewhere")
		XCTAssertEqual(try renamed("'one'", in: "app/presenters/ProductPresenter.php", 2).keys.sorted(), ["Product/list.latte", "presenters/ProductPresenter.php"])
	}

	func testChosenViews() throws {
		let files = [
			"app/presenters/CronPresenter.php": "<?php class CronPresenter extends \\Nette\\Application\\UI\\Presenter { function renderDefault() { $this->template->log = 1; } function actionNews() { $this->setView('default'); } function renderNews() { $this->template->log = 2; } function renderIp() { $this->template->log = 3; } }",
			"app/templates/Cron/default.latte": "{$log}", "app/templates/Cron/ip.latte": "{$log}",
		]
		let expected = try renamed("$log", in: "app/templates/Cron/default.latte", files: files)
		XCTAssertEqual(expected, ["Cron/default.latte": "{$new}", "presenters/CronPresenter.php": files["app/presenters/CronPresenter.php"]?.replacing("log = 1", with: "new = 1").replacing("log = 2", with: "new = 2")])
		XCTAssertEqual(try renamed("log = 2", in: "app/presenters/CronPresenter.php", files: files), expected)
	}

	func testLabelsOfIncludes() throws {
		let expected = ["Product/box.latte": "{default $new = null}{$new->name}", "Product/show.latte": base["app/templates/Product/show.latte"]?.replacing("product:", with: "new:"), "?app/Helper.php": "unknownType"]
		XCTAssertEqual(try renamed("product:", in: "app/templates/Product/show.latte"), expected)
		XCTAssertEqual(try renamed("$product->", in: "app/templates/Product/box.latte"), expected)
	}

	func testLoopsStayInside() throws {
		let path = "app/templates/Product/list.latte", text = try XCTUnwrap(base[path])
		XCTAssertEqual(try renamed("$item->x", in: path), ["Product/list.latte": text.replacing("as $item\"", with: "as $new\"").replacing("$item->x", with: "$new->x").replacing("<li>{$item}", with: "<li>{$new}")])
		XCTAssertEqual(try renamed("$item} ", in: path), ["Product/list.latte": text.replacing("as $item}{$item} ", with: "as $new}{$new} ")])
		XCTAssertEqual(try renamed("$product}{$", in: path), ["Product/list.latte": text.replacing("$product", with: "$new")])
		XCTAssertThrowsError(try renamed("$item} ", in: path, to: "items"))
		XCTAssertThrowsError(try renamed("$item->x", in: path, to: "one"))
		XCTAssertNoThrow(try renamed("$item->x", in: path, to: "product"))
	}

	func testValuesMadeInTemplates() throws {
		func inside(_ text: String, _ at: String) throws -> String? { try renamed(at, in: "a.latte", files: ["a.latte": text])["a.latte"] }
		XCTAssertEqual(try inside("{if $a}{var $x = 1}{else}{var $x = 2}{/if}{$x}", "$x}"), "{if $a}{var $new = 1}{else}{var $new = 2}{/if}{$new}")
		XCTAssertEqual(try inside("{define card, $x, int $y = 1}{$x}{/define}{include card, x: $x}{foreach $a as $x => $z}{$x}{/foreach}", "$x}{/d"), "{define card, $new, int $y = 1}{$new}{/define}{include card, new: $x}{foreach $a as $x => $z}{$x}{/foreach}")
		XCTAssertEqual(try inside("{capture $x}a{/capture}{$x|upper:$x}{* $x *}", "$x|"), "{capture $new}a{/capture}{$new|upper:$new}{* $x *}")
		XCTAssertEqual(try inside("{var $x = 1, $y = $x}{do $x = $x + 1}{$x}", "$x}{d"), "{var $new = 1, $y = $new}{do $new = $new + 1}{$new}")
		XCTAssertThrowsError(try renamed("$user", in: "a.latte", files: ["a.latte": "{$user->id}"]))
		XCTAssertThrowsError(try renamed("$form", in: "a.latte", files: ["a.latte": "{form x}{$form['a']}{/form}"]))
	}

	func testOtherBranchReadsWhatWasGiven() throws {
		let files = [
			"app/presenters/APresenter.php": "<?php class APresenter extends \\Nette\\Application\\UI\\Presenter { function renderShow() { $this->template->x = 1; } }",
			"app/templates/A/show.latte": "{if $a}{var $x = 1}{if $x}{else}{$x}{/if}{else}{$x}{/if}",
		]
		XCTAssertEqual(try renamed("$x}{/if}{/if}", in: "app/templates/A/show.latte", files: files.merging(["app/templates/A/show.latte": "{if $a}{var $x = 1}{else}{if $b}{$x}{/if}{/if}"]) { $1 }).count, 2)
		XCTAssertEqual(try renamed("x = 1", in: "app/presenters/APresenter.php", 0, files: files)["A/show.latte"], "{if $a}{var $new = 1}{if $new}{else}{$new}{/if}{else}{$new}{/if}")
	}

	func testRenderedFiles() throws {
		let files = [
			"app/Mailer.php": """
			<?php namespace App; class User { public string $name; } class Mailer {
				function send(array $values) { $values['link'] = 'x'; log($values['link'], $values['email']); (new Engine)->renderToString(__DIR__ . '/a.latte', $values); }
				function user(User $user) { $user->link = 'x'; (new Engine)->renderToString(__DIR__ . '/b.latte', $user); }
				function other() { $id = 1; $this->template->id = 1; (new Engine)->renderToString(__DIR__ . '/c.latte', compact('id')); }
			}
			""",
			"app/a.latte": "{$link}", "app/b.latte": "{$link}{$name}", "app/c.latte": "{$id}",
		]
		XCTAssertEqual(try renamed("$link", in: "app/a.latte", files: files), ["app/a.latte": "{$new}", "app/Mailer.php": files["app/Mailer.php"]?.replacing("['link']", with: "['new']")])
		XCTAssertEqual(try renamed("->link", in: "app/Mailer.php", 3, files: files), ["app/b.latte": "{$new}{$name}", "app/Mailer.php": files["app/Mailer.php"]?.replacing("->link", with: "->new")])
		// Named by a class and by `compact()`.
		XCTAssertThrowsError(try renamed("$name", in: "app/b.latte", files: files))
		XCTAssertThrowsError(try renamed("$id", in: "app/c.latte", files: files))
	}

	func testUsagesAndTakenNames() throws {
		XCTAssertEqual(try variables(base, "$product->name", in: "app/templates/Product/row.latte", 1)?.usages().map { short($0.path) },
		               ["app/Helper.php", "presenters/BasePresenter.php"] + Array(repeating: "presenters/ProductPresenter.php", count: 2) + ["Product/row.latte"] + Array(repeating: "Product/show.latte", count: 6))
		for name in ["menu", "items", "item", "user", "this", "1a"] { XCTAssertThrowsError(try renamed("$product->on", in: "app/templates/Product/show.latte", to: name), name) }
		// The code for all actions reads it, so the list would have two of the name.
		XCTAssertThrowsError(try renamed("$product->on", in: "app/templates/Product/show.latte", to: "one"))
		XCTAssertNoThrow(try renamed("$product", in: "app/templates/Order/show.latte", to: "one"))
		// Code that has nothing to do with templates.
		XCTAssertNil(try variables(base, "= $product;", in: "app/presenters/ProductPresenter.php", 4)?.rename())
	}
}
