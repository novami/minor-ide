import XCTest
@testable import MinorIDE

final class LattePresenterTests: XCTestCase {
	private let files = [
		"app/templates/@layout.latte": "<a n:href=\"Product:show, 1\" n:class=\"$presenter->isLinkCurrent('Product:*') ? active\">Product: x</a>{link \"Product:$action\"}{plink //:Product:}{link Order:show}{if $user->isAllowed('Product')}{/if}",
		"app/templates/Product/show.latte": "{link show}{include '../Product/row.latte'}",
		"app/templates/Product/row.latte": "<form action=\"/product/save\"><img src=\"/img/product/a.png\">",
		"app/templates/Product.old.latte": "",
		"app/templates/Order/show.latte": "{include '../Product/row.latte'}",
		"app/presenters/BasePresenter.php": "<?php abstract class BasePresenter extends \\Nette\\Application\\UI\\Presenter { function go($to) { $this->redirect('Product:' . $to); $a = [['Product:show']];\n$b = 'Product'; } }",
		"app/presenters/ProductPresenter.php": "<?php // Product: 'Product:show'\nclass ProductPresenter extends BasePresenter { function renderShow() { $this->redirect(301, 'Product:', Product::class); } }",
		"app/presenters/OrderPresenter.php": "<?php class OrderPresenter extends BasePresenter { function renderShow() { $this->link('Product:Order:show'); } }",
		"app/Product.php": "<?php class Product {}",
		"app/RouterFactory.php": "<?php class RouterFactory { function create($r) { $r->addRoute('x', ['presenter' => 'Product', 'action' => 'show']); $r->addRoute('product/<id>', 'Product:show'); } }",
		"app/config.neon": "routes:\n\tproduct: Product:show\nsetup:\n\t- addResource(Product)\n\t- addResource(Products)\n\t- App\\Product\n\t- App\\ProductPresenter\nparameters:\n\tProduct: 1\n",
		"www/app.js": "fetch('/product/show'); fetch(`/product?x`); fetch('/products'); x = 'Product:show';",
	]

	private func presenter(_ path: String, _ files: [String: String]? = nil) -> LattePresenter? {
		let sources = (files ?? self.files).mapValues { Array($0.utf8) }, index = PHPIndex(), isPage = { (path: String) in path.hasSuffix(".js") }
		for (path, source) in sources where path.hasSuffix(".php") { index.update(path, source: source) }
		let navigation = LatteNavigation(files: Set(sources.keys.filter { !isPage($0) }), index: index) { sources[$0] }
		return LattePresenter(path, owners: LatteOwners(navigation: navigation), pages: LattePages(files: sources.keys.filter(isPage)) { sources[$0] })
	}

	/// The text with the certain places changed, or the possible ones.
	private func changed(_ found: LattePresenter, _ files: [String: String], possible: Bool) -> [String: String] {
		let all = possible ? found.possible.map { ($0.path, $0.range, PossiblePlace.Reason?.some($0.reason)) } : found.places.flatMap { file, ranges in ranges.map { (file, $0, nil) } }
		return Dictionary(grouping: all, by: \.0).reduce(into: [:]) { result, item in
			var text = Array(files[item.key]!.utf8)
			for place in item.value.sorted(by: { $0.1.lowerBound > $1.1.lowerBound }) { text.replaceSubrange(Int(place.1.lowerBound)..<Int(place.1.upperBound), with: Array(LattePresenter.text("BigGoods", place.2).utf8)) }
			result[LatteNavigation.name(item.key)] = String(decoding: text, as: UTF8.self)
		}
	}

	func testLinksRoutesAndTemplates() throws {
		let found = try XCTUnwrap(presenter("app/presenters/ProductPresenter.php"))
		XCTAssertEqual(found.templates, ["app/templates/Product", "app/templates/Product.old.latte"])
		XCTAssertEqual(found.templates.map { found.target(of: $0, for: "Goods") }, ["app/templates/Goods", "app/templates/Goods.old.latte"])
		XCTAssertFalse(found.isInOwnFolder)
		XCTAssertEqual(changed(found, files, possible: false), [
			"@layout.latte": "<a n:href=\"BigGoods:show, 1\" n:class=\"$presenter->isLinkCurrent('BigGoods:*') ? active\">Product: x</a>{link \"BigGoods:$action\"}{plink //:BigGoods:}{link Order:show}{if $user->isAllowed('Product')}{/if}",
			"BasePresenter.php": "<?php abstract class BasePresenter extends \\Nette\\Application\\UI\\Presenter { function go($to) { $this->redirect('BigGoods:' . $to); $a = [['Product:show']];\n$b = 'Product'; } }",
			"ProductPresenter.php": "<?php // Product: 'Product:show'\nclass ProductPresenter extends BasePresenter { function renderShow() { $this->redirect(301, 'BigGoods:', Product::class); } }",
			"RouterFactory.php": "<?php class RouterFactory { function create($r) { $r->addRoute('x', ['presenter' => 'BigGoods', 'action' => 'show']); $r->addRoute('product/<id>', 'Product:show'); } }",
		])
		XCTAssertEqual(changed(found, files, possible: true), [
			"@layout.latte": files["app/templates/@layout.latte"]!.replacing("isAllowed('Product')", with: "isAllowed('BigGoods')"),
			"row.latte": "<form action=\"/big-goods/save\"><img src=\"/img/product/a.png\">",
			"BasePresenter.php": files["app/presenters/BasePresenter.php"]!.replacing("'Product:show'", with: "'BigGoods:show'"),
			"RouterFactory.php": files["app/RouterFactory.php"]!.replacing("'Product:show'", with: "'BigGoods:show'"),
			"config.neon": "routes:\n\tproduct: BigGoods:show\nsetup:\n\t- addResource(BigGoods)\n\t- addResource(Products)\n\t- App\\Product\n\t- App\\ProductPresenter\nparameters:\n\tProduct: 1\n",
			"app.js": "fetch('/big-goods/show'); fetch(`/big-goods?x`); fetch('/products'); x = 'Product:show';",
		])
		// Not one with pages of its own.
		XCTAssertNil(presenter("app/presenters/BasePresenter.php"))
		XCTAssertNil(presenter("app/Product.php"))
	}

	/// The same name in two modules.
	func testModules() throws {
		let files = [
			"app/Admin/Sign/SignPresenter.php": "<?php namespace App\\Admin\\Sign; class SignPresenter extends \\P { function a() { $this->redirect('Sign:in'); $this->link(':Front:Sign:in'); $this->link(':Sign:in'); } }",
			"app/Admin/Sign/in.latte": "{link in}{link :Admin:Sign:in}",
			"app/Front/Sign/SignPresenter.php": "<?php namespace App\\Front\\Sign; class SignPresenter extends \\P {}",
			"app/Front/Sign/in.latte": "",
			"app/Router.php": "<?php class Router { function a($r) { $r->addRoute('a', ['presenter' => 'Sign']); $r->addRoute('b', ['presenter' => 'Admin:Sign']); } }",
		]
		let found = try XCTUnwrap(presenter("app/Admin/Sign/SignPresenter.php", files))
		XCTAssertTrue(found.isInOwnFolder)
		XCTAssertEqual(found.templates, [])
		XCTAssertEqual(changed(found, files, possible: false), [
			"SignPresenter.php": files["app/Admin/Sign/SignPresenter.php"]!.replacing("'Sign:in'", with: "'BigGoods:in'"),
			"in.latte": "{link in}{link :Admin:BigGoods:in}",
			"Router.php": files["app/Router.php"]!.replacing("Admin:Sign", with: "Admin:BigGoods"),
		])
		XCTAssertEqual(found.possible.map(\.reason), [.elsewhere, .text])
	}
}
