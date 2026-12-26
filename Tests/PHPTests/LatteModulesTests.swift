import XCTest
@testable import MinorIDE

final class LatteModulesTests: XCTestCase {
	func testMapping() {
		func mapping(_ neon: String) -> PresenterMapping { PresenterMapping(neon: [Array(neon.utf8)]) }
		let cases = [
			("application:\n\tmapping: App\\UI\\*\\**Presenter\n", [("Admin:Product", "App\\UI\\Admin\\Product\\ProductPresenter"), ("Home", "App\\UI\\Home\\HomePresenter"), ("Admin:Shop:Cart", "App\\UI\\Admin\\Shop\\Cart\\CartPresenter")]),
			("application:\n\terrorPresenter: Error\n\tmapping:\n\t\t*: App\\*Module\\Presenters\\*Presenter\n\t\tApi: App\\Api\\*Presenter\n", [("Admin:Product", "App\\AdminModule\\Presenters\\ProductPresenter"), ("Home", "App\\Presenters\\HomePresenter"), ("Api:User", "App\\Api\\UserPresenter")]),
			("application:\n\tmapping: {Front: [App\\Front, *, *Presenter]}\n", [("Front:Shop:Cart", "App\\Front\\Shop\\CartPresenter"), ("Admin:Cart", "AdminModule\\CartPresenter")]),
			("services:\n\tmapping: x\n", [("Admin:Cart", "AdminModule\\CartPresenter"), ("Cart", "CartPresenter"), ("Admin:Cart", "App\\Presentation\\Admin\\Cart\\CartPresenter")]),
		]
		for (neon, pairs) in cases {
			for (name, type) in pairs {
				XCTAssertTrue(mapping(neon).types(of: name).contains(type), type)
				XCTAssertEqual(mapping(neon).name(of: type), name)
			}
		}
		XCTAssertNil(mapping(cases[0].0).name(of: "App\\UI\\Admin\\Goods\\ProductPresenter"))
		XCTAssertNil(mapping(cases[0].0).name(of: "App\\Model\\Product"))
	}

	private let files = [
		"config/common.neon": "application:\n\tmapping: App\\UI\\*\\**Presenter\nrouting:\n\troutes:\n\t\tx: Admin:Product:show\n\t\ty: Front:Home:default\nacl:\n\t- addResource(Admin:Product)\n",
		"app/UI/BasePresenter.php": "<?php namespace App\\UI; abstract class BasePresenter extends \\Nette\\Application\\UI\\Presenter { function a() { $this->redirect(':Admin:Order:list'); $this->redirect('Order:list'); } }",
		"app/UI/Admin/Product/ProductPresenter.php": "<?php namespace App\\UI\\Admin\\Product; class ProductPresenter extends \\App\\UI\\BasePresenter { function b($x) { $this->redirect('Order:list'); $this->redirect('show'); $this->link('//:Front:Home:' . $x); $this->link(':Admin:Product:'); } }",
		"app/UI/Admin/Product/show.latte": "{link Order:list}{link show}<a n:href=\":Front:Home:default\">Admin: x</a>{if $presenter->isLinkCurrent(':Admin:Order:*')}{/if}{if $presenter->isModuleCurrent('Admin')}{/if}",
		"app/UI/Admin/Order/OrderPresenter.php": "<?php namespace App\\UI\\Admin\\Order; class OrderPresenter extends \\App\\UI\\BasePresenter { function c() { $this->redirect('Product:show', ['Admin:Order']); } }",
		"app/UI/Front/Home/HomePresenter.php": "<?php namespace App\\UI\\Front\\Home; class HomePresenter extends \\App\\UI\\BasePresenter { function d() { $this->redirect(':Admin:Product:show'); } }",
		"app/UI/Front/Home/default.latte": "{plink //:Admin:Order:list, 1}{link Home:}",
		"app/Router.php": "<?php class Router { function a($r) { $r->addRoute('a', ['presenter' => 'Admin:Product', 'action' => 'show']); $r->addRoute('b', 'Admin:Order:list'); $r->withModule('Admin'); } }",
		"app/Menu.php": "<?php class Menu { function a($g, $c) { $g->link('Admin:Order:list'); $c->link(':Admin:Order:list'); } }",
	]

	/// The files after the change, with the possible places too when asked for.
	private func changed(_ moved: [String], _ renames: [String: String], possible: Bool = false, _ files: [String: String]? = nil) throws -> (files: [String: String], isLost: Bool) {
		let files = files ?? self.files, sources = files.mapValues { Array($0.utf8) }, index = PHPIndex()
		for (path, source) in sources where path.hasSuffix(".php") { index.update(path, source: source) }
		let navigation = LatteNavigation(files: Set(files.keys), index: index) { sources[$0] }
		let plan = try XCTUnwrap(LatteModules(moved: Set(moved), owners: LatteOwners(navigation: navigation))).plan(Dictionary(uniqueKeysWithValues: renames.map { ($0.key.lowercased(), $0.value) }))
		var edits = possible ? [:] : plan.edits
		if possible { for item in plan.possible { edits[item.place.path, default: []].append(.init(range: item.place.range, text: item.text ?? "?")) } }
		return (Dictionary(uniqueKeysWithValues: edits.map { path, list in
			var text = sources[path]!
			for edit in list.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) { text.replaceSubrange(Int(edit.range.lowerBound)..<Int(edit.range.upperBound), with: Array(edit.text.utf8)) }
			return (LatteNavigation.name(path), String(decoding: text, as: UTF8.self))
		}), plan.isLost)
	}

	private func file(_ name: String, _ replacements: [(String, String)]) -> String {
		replacements.reduce(files.first { LatteNavigation.name($0.key) == name }?.value ?? "") { text, item in
			XCTAssertTrue(text.contains(item.0), item.0)
			return text.replacing(item.0, with: item.1)
		}
	}

	/// The whole module gets another name, so links within it stay.
	func testModule() throws {
		let moved = ["app/UI/Admin/Product/ProductPresenter.php", "app/UI/Admin/Order/OrderPresenter.php"]
		let renames = ["App\\UI\\Admin\\Product\\ProductPresenter": "App\\UI\\Back\\Product\\ProductPresenter", "App\\UI\\Admin\\Order\\OrderPresenter": "App\\UI\\Back\\Order\\OrderPresenter"]
		let sure = try changed(moved, renames)
		XCTAssertFalse(sure.isLost)
		XCTAssertEqual(sure.files, [
			"BasePresenter.php": file("BasePresenter.php", [(":Admin:Order", ":Back:Order")]), "ProductPresenter.php": file("ProductPresenter.php", [(":Admin:Product:", ":Back:Product:")]),
			"show.latte": file("show.latte", [(":Admin:Order", ":Back:Order")]), "HomePresenter.php": file("HomePresenter.php", [(":Admin:Product", ":Back:Product")]),
			"default.latte": file("default.latte", [(":Admin:Order", ":Back:Order")]), "Router.php": file("Router.php", [("'Admin:Product'", "'Back:Product'")]), "Menu.php": file("Menu.php", [("':Admin:Order", "':Back:Order")]),
		])
		XCTAssertEqual(try changed(moved, renames, possible: true).files, [
			"common.neon": file("common.neon", [("Admin:Product", "Back:Product")]), "show.latte": file("show.latte", [("'Admin'", "'Back'")]), "OrderPresenter.php": file("OrderPresenter.php", [("'Admin:Order'", "'Back:Order'")]),
			"Router.php": file("Router.php", [("'Admin:Order", "'Back:Order"), ("'Admin')", "'Back')")]), "Menu.php": file("Menu.php", [("('Admin:Order", "('Back:Order")]),
		])
	}

	/// One presenter goes to another module, what it links to and what links to it say the module now.
	func testPresenter() throws {
		let moved = ["app/UI/Admin/Product/ProductPresenter.php"], old = "App\\UI\\Admin\\Product\\ProductPresenter"
		XCTAssertEqual(try changed(moved, [old: "App\\UI\\Front\\Goods\\GoodsPresenter"]).files, [
			"ProductPresenter.php": file("ProductPresenter.php", [("'Order:list'", "':Admin:Order:list'"), ("//:Front:Home:", "//:Front:Home:"), (":Admin:Product:", ":Front:Goods:")]),
			"show.latte": file("show.latte", [("{link Order:list}", "{link :Admin:Order:list}")]), "OrderPresenter.php": file("OrderPresenter.php", [("'Product:show'", "':Front:Goods:show'")]),
			"HomePresenter.php": file("HomePresenter.php", [(":Admin:Product", ":Front:Goods")]), "Router.php": file("Router.php", [("'Admin:Product'", "'Front:Goods'")]),
		])
		// To a place where Nette does not look.
		let lost = try changed(moved, [old: "App\\Product\\ProductPresenter"])
		XCTAssertTrue(lost.isLost)
		XCTAssertEqual(lost.files, [:])
	}

	/// The namespace that is a part of the name of a presenter, unlike that of a module.
	func testNamespaceOfThePresenter() {
		let own = PresenterMapping(neon: [Array("application:\n\tmapping: App\\UI\\*\\**Presenter\n".utf8)]), module = PresenterMapping(neon: [Array("application:\n\tmapping: App\\UI\\*\\*Presenter\n".utf8)])
		let types = ["App\\UI\\Product\\ProductPresenter", "App\\UI\\Admin\\Product\\ProductPresenter", "App\\UI\\Product\\OrderPresenter", "App\\Presentation\\Product\\ProductPresenter", "ProductPresenter"]
		XCTAssertEqual(types.map(own.needsNamespace), [true, true, false, false, false])
		XCTAssertEqual(types.map(module.needsNamespace), [false, false, false, false, false])
		XCTAssertEqual(types.map(PresenterMapping(neon: []).needsNamespace), [false, false, false, true, false])
	}

	/// The settings name the module, so another namespace is not another module.
	func testModuleOfTheSettings() throws {
		var files = files
		files["config/common.neon"] = "application:\n\tmapping:\n\t\tAdmin: App\\UI\\Admin\\*\\*Presenter\n"
		files["app/Extra.php"] = "<?php $factory->setMapping([]);"
		let sources = files.mapValues { Array($0.utf8) }, index = PHPIndex()
		for (path, source) in sources where path.hasSuffix(".php") { index.update(path, source: source) }
		let navigation = LatteNavigation(files: Set(files.keys), index: index) { sources[$0] }
		// Settings in PHP are not read, which is said when a presenter gets another name.
		let unread = try XCTUnwrap(LatteModules(moved: ["app/UI/Admin/Product/ProductPresenter.php"], owners: LatteOwners(navigation: navigation)))
		XCTAssertEqual([["app\\ui\\productpresenter": "App\\ProductPresenter"], ["app\\menu": "App\\X\\Menu"]].map { unread.plan($0).isUnread }, [true, false])
		XCTAssertNil(LatteModules(moved: ["app/Menu.php"], owners: LatteOwners(navigation: navigation)))
		let api = [
			"a.neon": "application:\n\tmapping:\n\t\tApi: App\\Api\\Presenters\\*Presenter\n",
			"app/Api/Presenters/UserPresenter.php": "<?php namespace App\\Api\\Presenters; class UserPresenter extends \\P { function a() { $this->redirect(':Api:User:list'); } }",
		]
		let found = try changed(["app/Api/Presenters/UserPresenter.php"], ["App\\Api\\Presenters\\UserPresenter": "App\\Rest\\Presenters\\UserPresenter"], api)
		XCTAssertEqual(found.files, [:])
		XCTAssertTrue(found.isLost)
	}
}
