import XCTest
@testable import MinorIDE

final class LatteOwnersTests: XCTestCase {
	private let files = [
		"vendor/nette/forms/Form.php": """
		<?php namespace Nette\\Forms; class Container { function addText(string $name): Controls\\TextInput {} function addContainer($name): static {} function setDefaults($a): static {} }
		class Form extends Container {} namespace Nette\\Application\\UI; class Form extends \\Nette\\Forms\\Form { function hasErrors(): bool {} }
		""",
		"app/Model.php": """
		<?php namespace App; class Item { public string $label; } class Product { public string $title; public Item $item; }
		class Products { /** @return Product[] */ function all(): array {} function get(int $id): ?Product {} }
		class Filler { static function fill(\\Nette\\Application\\UI\\Form $form) { $form->addText('filled'); } }
		""",
		"app/presenters/BasePresenter.php": """
		<?php namespace App; class BasePresenter extends \\Nette\\Application\\UI\\Presenter {
			protected Products $products;
			function beforeRender() { $tmp = $this->getTemplate(); $tmp->{'menu'} = [new Item]; $tmp->setParameters(['first' => new Item]); }
			static function createForm(): \\Nette\\Application\\UI\\Form { $form = new \\Nette\\Application\\UI\\Form(); $form->addText('company'); return $form; }
		}
		""",
		"app/presenters/ProductPresenter.php": """
		<?php namespace App; use Nette\\Application\\UI\\Form; class ProductPresenter extends BasePresenter {
			function renderShow(int $id) { $this->template->product = $this->products->get($id); $this->getTemplate()->{'all'} = $this->products->all(); }
			function renderOther() { $this->template->hidden = new Item; }
			function createComponentEditForm(): Form {
				$form = self::createForm();
				$name = $form->addText('name', 'Name')->setRequired('text');
				$name->addRule('email');
				$items = $form->addContainer('items');
				for (;;) { $one = $items->addContainer($i); $one->addText('count'); }
				$form['extra'] = new Extra; Filler::fill($form);
				$form->onSuccess[] = [$this, 'saved'];
				return $form;
			}
			function createComponentOpenForm(): Form { $form = new Form; foreach (['zip'] as $x) { $form->addText($x); } return $form; }
			function createComponentMadeForm(): Form { return $this->factory->create(); }
			function createComponentLateForm(): Form { $form = new Form; $form->addText('a'); return $form; }
			function actionLate() { $form = $this['lateForm']; $form->addText('b'); }
			function createComponentMenu(): Menu {}
		}
		""",
		"app/templates/@layout.latte": "",
		"app/templates/Product/show.latte": "{form editForm}{include 'row.latte'}{/form}",
		"app/templates/Product/row.latte": "",
		"app/templates/part.latte": "",
		"app/templates/Product/box.latte": "",
		"app/templates/Product/list.latte": "{varType App\\Product[] $all}{foreach $all as $one}{include 'box.latte', one: $one, 'title' => 'x', item => $one->item, menu: 1}{/foreach}{include 'box.latte', one: $all[0]}",
		"app/templates/Mails/welcome.latte": "{include 'foot.latte'}",
		"app/templates/Mails/foot.latte": "",
		"app/templates/Mails/order.latte": "",
		"app/templates/Mails/bill.latte": "",
		"app/controls/Cart.php": """
		<?php namespace App; class Cart extends \\Nette\\Application\\UI\\Control {
			function render() { $this->template->setFile(__DIR__ . '/parts/small.latte'); $this->template->first = new Item; $this->template->render(); }
		}
		""",
		"app/controls/parts/small.latte": "",
		"app/Mailer.php": """
		<?php namespace App; class Mailer {
			function welcome(Product $product) { $file = sprintf('%s/../app/templates/Mails/welcome.latte', $this->root); $product->link = $product->made; (new Engine)->renderToString($file, $product); }
			function order() { $values = ['item' => new Item]; $values['count'] = 1; $this->send($values + ['extra' => new Product]); }
			private function send(array $values) { $latte = new Engine; $latte->renderToString(__DIR__ . '/templates/Mails/order.latte', $values); }
			function bill(Item $item) {
				$template = $this->factory->createTemplate(); $template->product = new Product; $template->setFile("$this->dir/Mails/bill.latte");
				$other = $this->factory->createTemplate(); $other->hidden = 1; $x = compact('item'); $template->setParameters(['y' => $item]);
			}
		}
		""",
	]

	private func owners(_ database: PHPDatabase? = nil) -> LatteOwners {
		let sources = files.mapValues { Array($0.utf8) }, index = PHPIndex()
		for (path, source) in sources where path.hasSuffix(".php") { index.update(path, source: source) }
		return LatteOwners(navigation: LatteNavigation(files: Set(files.keys.filter { !$0.hasPrefix("vendor/") }), index: index) { sources[$0] }, database: database)
	}

	private func marked(_ text: String) -> (source: [UInt8], offset: Int) {
		var source = Array(text.utf8)
		let offset = source.firstIndex(of: UInt8(ascii: "^")) ?? 0
		source.remove(at: offset)
		return (source, offset)
	}

	private func proposed(_ text: String, in path: String = "app/templates/Product/show.latte") -> [String] {
		let (source, offset) = marked(text), owners = owners()
		return LatteCode.proposals(at: offset, template: source, path: path, index: owners.navigation.index, given: owners.variables(of: path)).items.map(\.label)
	}

	/// What is written where the name leads.
	private func found(_ text: String, in path: String = "app/templates/Product/show.latte") -> [String] {
		let (source, offset) = marked(text), owners = owners()
		return LatteForms(owners: owners).definitions(at: offset, source: source, path: path).map {
			LatteNavigation.name($0.path) + ":" + String(decoding: Array((files[$0.path] ?? "").utf8)[$0.range], as: UTF8.self)
		}
	}

	func testVariablesOfPresenters() {
		XCTAssertEqual(proposed("{$product->^}"), ["item", "title"])
		XCTAssertEqual(proposed("{foreach $all as $one}{$one->item->^}{/foreach}"), ["label"])
		XCTAssertEqual(proposed("{foreach $menu as $one}{$one->^}{/foreach}"), ["label"])
		XCTAssertEqual(proposed("{$first->^}", in: "app/templates/@layout.latte"), ["label"])
		XCTAssertEqual(proposed("{$^}").filter { ["$product", "$hidden", "$all", "$menu", "$user"].contains($0) }, ["$all", "$menu", "$product", "$user"])
		XCTAssertFalse(proposed("{$^}", in: "app/templates/@layout.latte").contains("$product"))
		// A part included by the template has the variables too.
		XCTAssertEqual(proposed("{$product->^}", in: "app/templates/Product/row.latte"), ["item", "title"])
		// What the template says goes first.
		XCTAssertEqual(proposed("{varType App\\Item $product}{$product->^}"), ["label"])
		XCTAssertEqual(proposed("{var $product = new App\\Item}{$product->^}"), ["label"])
	}

	func testVariablesOfIncludes() {
		let box = "app/templates/Product/box.latte"
		XCTAssertEqual(proposed("{$one->^}", in: box), ["item", "title"])
		XCTAssertEqual(proposed("{$item->^}", in: box), ["label"])
		let owners = owners(), title = owners.variables(of: box).first { $0.name == "title" }
		XCTAssertEqual(title?.places.map(\.value), ["'x'"])
		XCTAssertEqual(title?.places.map { String(decoding: Array((files[$0.path] ?? "").utf8)[Int($0.name.lowerBound)..<Int($0.name.upperBound)], as: UTF8.self) }, ["title"])
	}

	func testVariablesOfRenderedFiles() {
		func names(_ path: String) -> [String] { owners().variables(of: path).map(\.name) }
		XCTAssertEqual(names("app/templates/Mails/welcome.latte"), ["item", "link", "made", "title"])
		XCTAssertEqual(proposed("{$item->^}", in: "app/templates/Mails/foot.latte"), ["label"])
		XCTAssertEqual(names("app/templates/Mails/order.latte"), ["count", "extra", "item"])
		XCTAssertEqual(proposed("{$extra->item->^}", in: "app/templates/Mails/order.latte"), ["label"])
		XCTAssertEqual(names("app/templates/Mails/bill.latte").filter { !["basePath", "baseUrl", "flashes"].contains($0) }, ["product", "user", "y"])
		XCTAssertEqual(proposed("{$first->^}", in: "app/controls/parts/small.latte"), ["label"])
		XCTAssertEqual(owners().renderers(of: "app/templates/Mails/order.latte").map(\.path), ["app/Mailer.php"])
	}

	func testNamesOfTemplatesInPHP() throws {
		let owners = owners(), path = "app/Mailer.php", source = Array((files[path] ?? "").utf8), finder = try XCTUnwrap(owners.finder(path))
		func named(_ text: String) -> String? {
			source.firstRange(of: Array(text.utf8)).flatMap { finder.template(namedAt: $0.lowerBound + 2, owners.navigation.files) }
		}
		XCTAssertEqual(named("welcome.latte"), "app/templates/Mails/welcome.latte")
		XCTAssertEqual(named("order.latte"), "app/templates/Mails/order.latte")
		XCTAssertEqual(named("bill.latte"), "app/templates/Mails/bill.latte")
		XCTAssertNil(named("$values + "))
	}

	func testVariablesLeadToThePresenter() {
		let (source, offset) = marked("{$al^l}{var $all = 1}"), owners = owners(), path = "app/templates/Product/show.latte"
		let found = LatteCode.definitions(at: offset, template: source, path: path, index: owners.navigation.index, given: owners.variables(of: path))
		XCTAssertEqual(found.map(\.path), ["app/presenters/ProductPresenter.php"])
		XCTAssertEqual(found.first.map { String(decoding: Array((files[$0.path] ?? "").utf8)[Int($0.symbol.nameRange.lowerBound)..<Int($0.symbol.nameRange.upperBound)], as: UTF8.self) }, "all")
	}

	func testFormsAndFields() {
		XCTAssertEqual(found("{form edit^Form}{/form}"), ["ProductPresenter.php:createComponentEditForm"])
		XCTAssertEqual(found("{control me^nu}"), ["ProductPresenter.php:createComponentMenu"])
		XCTAssertEqual(found("{form editForm}{input na^me}{/form}"), ["ProductPresenter.php:name"])
		XCTAssertEqual(found("<form n:name=\"editForm\"><input n:name=\"comp^any\"></form>"), ["BasePresenter.php:company"])
		XCTAssertEqual(found("{form editForm}{formContainer items}{label cou^nt /}{/formContainer}{/form}"), ["ProductPresenter.php:count"])
		XCTAssertEqual(found("{form openForm}{input z^ip}{/form}"), ["ProductPresenter.php:zip"])
		XCTAssertEqual(found("{input fil^led}", in: "app/templates/Product/row.latte"), ["Model.php:filled"])
	}

	func testFormProposals() {
		func proposed(_ text: String, in path: String = "app/templates/Product/show.latte") -> [String]? {
			let (source, offset) = marked(text)
			return LatteForms(owners: owners()).proposals(at: offset, source: source, path: path)?.items.map(\.label)
		}
		XCTAssertEqual(proposed("{form ^"), ["editForm", "openForm", "madeForm", "lateForm"])
		XCTAssertEqual(proposed("{control m^}")?.contains("menu"), true)
		XCTAssertEqual(proposed("{form editForm}{input n^\n{/form}"), ["company", "name", "extra", "filled"])
		XCTAssertEqual(proposed("{form editForm}{formContainer items}<input n:name=\"^\">{/formContainer}{/form}"), ["count"])
		XCTAssertNil(proposed("{$a^}"))
		XCTAssertNil(proposed("{input name, ^}"))
	}

	func testFormProblems() {
		func problems(_ text: String, in path: String = "app/templates/Product/show.latte") -> [String] {
			LatteForms(owners: owners()).problems(source: Array(text.utf8), path: path).map { "\($0.kind) \($0.name)" }
		}
		XCTAssertEqual(problems("""
		{form editForm}{input name}{input company}{label extra /}{input filled}{input nope}{label name: /}{input $x}{input items-0-count}
		{formContainer items}{input any}{/formContainer}{/form}{input outside}{form nopeForm}{input a}{/form}{control nope}{control $x}{control "a-$b"}
		"""), ["unknownField nope", "unknownComponent nopeForm", "unknownComponent nope"])
		// Not all of these forms is known.
		XCTAssertEqual(problems("{form openForm}{input any}{/form}{form madeForm}{input any}{/form}{form lateForm}{input any}{/form}{form $form}{input any}{/form}"), [])
		XCTAssertEqual(problems("{form nope}{/form}", in: "app/templates/Product/row.latte"), [])
		XCTAssertEqual(problems("{form nope}{/form}", in: "app/templates/@layout.latte"), [])
	}
}
