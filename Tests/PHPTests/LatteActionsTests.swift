import XCTest
@testable import MinorIDE

final class LatteActionsTests: XCTestCase {
	private let files = [
		"app/templates/@layout.latte": "<a n:href=\"Product:show, 1\" n:class=\"$presenter->isLinkCurrent('Product:show') ? active\"></a><a n:href=\"Order:show\"></a><a n:href=\"$item['link'] . ':'\"></a><a n:href=\"show\"></a>",
		"app/templates/Product/show.latte": "{link show}{link edit}{link this}{link show!}{plink :Product:show#top}{include '../Product/row.latte'}{if $presenter->getAction() === 'show'}show{/if}",
		"app/templates/Product/row.latte": "{link show}<a href=\"/product/show?id=1\">",
		"app/templates/Product/edit.latte": "{include 'show.latte'}",
		"app/templates/Product/default.latte": "<a n:href=\"Product:\"></a>{link Order:default}",
		"app/templates/Order/show.latte": "{link show}",
		"app/presenters/BasePresenter.php": """
		<?php namespace App; abstract class BasePresenter extends \\Nette\\Application\\UI\\Presenter {
			function menu() { return [['Product:show', 'x'], ['Order:show', 'y']]; }
			function back($to) { $this->redirect($to); $this->redirect('Other:' . $to); $this->redirect('show'); }
		}
		""",
		"app/presenters/ProductPresenter.php": """
		<?php namespace App; class ProductPresenter extends BasePresenter {
			function actionShow($id) { if (!$id) { $this->redirect($id ? 'show' : ':default'); } $this->setView('show'); }
			function renderShow() { $this->redirect(301, 'Product:show', ['show' => 1]); }
			function renderEdit() { $this->link('show!'); $this['show']; }
			function renderDefault() { $this->redirect('Product:'); }
			private function renderPart() {}
		}
		""",
		"app/presenters/OrderPresenter.php": "<?php namespace App; class OrderPresenter extends BasePresenter { function renderShow() { $this->redirect('show'); } function renderDefault() {} }",
		"app/Mailer.php": "<?php namespace App; class Mailer { function send($links) { return $links->link('Product:show', [1]); } }",
		"app/config.neon": "routes:\n\t'detail/<id>': Product:show\n\tproduct/show: Order:show\n",
		"www/app.js": "fetch('/product/show?id=' + id); fetch('/product/show-all'); x = 'show';",
	]

	private func prepare(_ text: String, in path: String, offset: Int = 0) throws -> LatteRename? {
		let source = Array((files[path] ?? "").utf8), place = try XCTUnwrap(source.firstRange(of: Array(text.utf8)))
		return try renaming().prepare(at: place.lowerBound + offset, source: source, path: path)
	}

	private func renaming() -> LatteRenaming {
		let sources = files.mapValues { Array($0.utf8) }, index = PHPIndex(), isPage = { (path: String) in path.hasSuffix(".js") }
		for (path, source) in sources where path.hasSuffix(".php") { index.update(path, source: source) }
		let navigation = LatteNavigation(files: Set(files.keys.filter { !isPage($0) }), index: index) { sources[$0] }
		return LatteRenaming(owners: LatteOwners(navigation: navigation), pages: LattePages(files: files.keys.filter(isPage)) { sources[$0] })
	}

	/// The changed files, with every possible place changed too when asked for.
	private func changed(_ rename: LatteRename, to name: String, all: Bool = false) throws -> [String: String] {
		let plan = try rename.plan(to: name)
		var edits = plan.edits.mapValues { $0.map { ($0, PossiblePlace.Reason?.none) } }
		if all { for place in rename.possible where place.reason != .runTime { edits[place.path, default: []].append((place.range, place.reason)) } }
		return Dictionary(uniqueKeysWithValues: edits.map { path, places in
			var source = Array((files[path] ?? "").utf8)
			for (range, reason) in places.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) {
				let range = Int(range.lowerBound)..<Int(range.upperBound)
				source.replaceSubrange(range, with: Array(plan.text(replacing: String(decoding: source[range], as: UTF8.self), reason).utf8))
			}
			return (LatteNavigation.name(LatteNavigation.folder(path)) + "/" + LatteNavigation.name(path), String(decoding: source, as: UTF8.self))
		})
	}

	func testActionFromEveryPlace() throws {
		var results: [[String: String]] = []
		for (text, path, offset, name) in [("renderShow", "app/presenters/ProductPresenter.php", 8, "renderFullDetail"), ("actionShow", "app/presenters/ProductPresenter.php", 0, "actionFullDetail"),
		                                   ("Product:show', ['", "app/presenters/ProductPresenter.php", 9, "fullDetail"), ("show}", "app/templates/Product/show.latte", 0, "fullDetail"),
		                                   ("Product:show', [1", "app/Mailer.php", 8, "FullDetail")] {
			let rename = try XCTUnwrap(prepare(text, in: path, offset: offset))
			XCTAssertEqual(rename.kind, .action)
			XCTAssertEqual(try rename.plan(to: name).moves, ["app/templates/Product/show.latte": "app/templates/Product/fullDetail.latte"])
			results.append(try changed(rename, to: name))
		}
		XCTAssertEqual(Set(results).count, 1)
		let result = results[0]
		XCTAssertEqual(result.keys.sorted(), ["Product/edit.latte", "Product/row.latte", "Product/show.latte", "app/Mailer.php", "presenters/ProductPresenter.php", "templates/@layout.latte"])
		XCTAssertEqual(result["templates/@layout.latte"], files["app/templates/@layout.latte"]?.replacing("Product:show", with: "Product:fullDetail"))
		XCTAssertEqual(result["Product/show.latte"], "{link fullDetail}{link edit}{link this}{link show!}{plink :Product:fullDetail#top}{include '../Product/row.latte'}{if $presenter->getAction() === 'show'}show{/if}")
		XCTAssertEqual(result["Product/edit.latte"], "{include 'fullDetail.latte'}")
		let code = try XCTUnwrap(result["presenters/ProductPresenter.php"])
		for part in ["actionFullDetail($id)", "renderFullDetail()", "$id ? 'fullDetail' : ':default'", "setView('fullDetail')", "'Product:fullDetail', ['show' => 1]", "link('show!'); $this['show']"] { XCTAssertTrue(code.contains(part), part) }
	}

	/// The index knows the files as they are on the disk, the editor has already more in one of them.
	func testCodeNotSavedYet() throws {
		let path = "app/presenters/ProductPresenter.php", template = "app/templates/Product/show.latte", index = PHPIndex()
		var sources = files.mapValues { Array($0.utf8) }
		for (path, source) in sources where path.hasSuffix(".php") { index.update(path, source: source) }
		let edited = Array((files[path] ?? "").replacing("namespace App;", with: "namespace App; use Some\\Longer\\Name;").utf8)
		sources[path] = edited
		let read = sources, navigation = LatteNavigation(files: Set(files.keys.filter { !$0.hasSuffix(".js") }), index: index.with(unsaved: [path: edited])) { read[$0] }
		let source = read[template] ?? [], offset = try XCTUnwrap(source.firstRange(of: Array("show}".utf8))).lowerBound
		let method = try XCTUnwrap(navigation.definitions(at: offset, source: source, path: template).first)
		XCTAssertEqual(String(decoding: edited[method.range], as: UTF8.self), "actionShow")
		let rename = try XCTUnwrap(LatteRenaming(owners: LatteOwners(navigation: navigation), pages: LattePages(files: []) { _ in nil }).prepare(at: offset, source: source, path: template))
		for range in try rename.plan(to: "detail").edits[path] ?? [] { XCTAssertEqual(String(decoding: edited[Int(range.lowerBound)..<Int(range.upperBound)], as: UTF8.self).lowercased(), "show") }
		// The index itself stays as the disk is.
		XCTAssertEqual(index.symbols(in: path).first?.members.first?.nameRange.lowerBound, index.with(unsaved: [:]).symbols(in: path).first?.members.first?.nameRange.lowerBound)
		XCTAssertNotEqual(index.symbols(in: path).first?.members.first?.nameRange.lowerBound, Int32(method.range.lowerBound))
	}

	func testPossiblePlaces() throws {
		let rename = try XCTUnwrap(prepare("renderShow", in: "app/presenters/ProductPresenter.php"))
		let found = rename.possible.map { "\(LatteNavigation.name($0.path)) \($0.reason)" }
		XCTAssertEqual(found, ["config.neon text", "config.neon address", "BasePresenter.php text", "BasePresenter.php elsewhere", "@layout.latte elsewhere", "row.latte address", "show.latte text", "app.js address",
		                       "BasePresenter.php runTime", "@layout.latte runTime"])
		let all = try changed(rename, to: "renderFullDetail", all: true)
		XCTAssertEqual(all["app/config.neon"], "routes:\n\t'detail/<id>': Product:fullDetail\n\tproduct/full-detail: Order:show\n")
		XCTAssertEqual(all["www/app.js"], "fetch('/product/full-detail?id=' + id); fetch('/product/show-all'); x = 'show';")
	}

	func testDefaultActionIsLeftOutOfLinks() throws {
		let result = try changed(XCTUnwrap(prepare("renderDefault", in: "app/presenters/ProductPresenter.php")), to: "renderList")
		XCTAssertEqual(result["Product/default.latte"], "<a n:href=\"Product:list\"></a>{link Order:default}")
		XCTAssertEqual(result["presenters/ProductPresenter.php"]?.contains("redirect('Product:list')"), true)
		XCTAssertEqual(result["presenters/ProductPresenter.php"]?.contains("'show' : ':list'"), true)
	}

	func testTemplateInTheTreeAndNames() throws {
		let rename = try XCTUnwrap(renaming().rename(template: "app/templates/Product/show.latte"))
		XCTAssertEqual(rename.name, "show.latte")
		for name in ["detail", "detail.latte"] { XCTAssertEqual(try changed(rename, to: name)["Product/row.latte"]?.hasPrefix("{link detail}"), true) }
		for (name, refusal) in [("edit", PHPRename.Refusal.taken), ("row.latte", .taken), ("a-b", .invalidName), ("this", .invalidName)] {
			XCTAssertThrowsError(try rename.plan(to: name)) { XCTAssertEqual($0 as? PHPRename.Refusal, refusal) }
		}
		XCTAssertEqual(try renaming().rename(template: "app/templates/Product/row.latte").kind, .file)
		// Another kind of method and one that Nette does not call.
		XCTAssertNil(try prepare("renderShow", in: "app/presenters/ProductPresenter.php")?.action(in: "actionShow"))
		XCTAssertNil(try prepare("renderPart", in: "app/presenters/ProductPresenter.php"))
	}

	func testSignals() throws {
		let sources = [
			"app/templates/Product/show.latte": "<a n:href=\"delete! $id\"></a>{link grid-delete!}{link Product:delete!}{link delete}{if $presenter->isLinkCurrent('delete!')}{/if}{control grid}",
			"app/templates/Order/show.latte": "{link delete!}",
			"app/presenters/ProductPresenter.php": "<?php class ProductPresenter extends \\Nette\\Application\\UI\\Presenter { function renderShow() { $this->redirect('delete!'); $this['grid']->link('delete!'); $a = ['delete!', 'delete']; $this->link($b . 'x!'); $this->link($b); } function handleDelete($id) {} function handleSort() {} }",
			"app/presenters/OrderPresenter.php": "<?php class OrderPresenter extends \\Nette\\Application\\UI\\Presenter { function renderShow() {} function handleDelete() {} }",
			"app/Grid.php": "<?php class Grid extends \\Nette\\Application\\UI\\Control { function handleDelete($id) { $this->link('delete!'); } }",
			"app/Grid.latte": "{link delete!, 1}{plink delete!}",
			"app/Queue.php": "<?php class Queue { function handleDelete() {} }",
			"www/a.js": "'?do=delete&id=1'; '?do=grid-delete'; '?undo=delete'; '?do=delete-all'",
		].mapValues { Array($0.utf8) }
		let index = PHPIndex(), pages = ["www/a.js"]
		for (path, source) in sources where path.hasSuffix(".php") { index.update(path, source: source) }
		func rename(_ text: String, _ path: String) throws -> LatteRename? {
			let navigation = LatteNavigation(files: Set(sources.keys).subtracting(pages), index: index) { sources[$0] }
			let source = sources[path] ?? [], place = try XCTUnwrap(source.firstRange(of: Array(text.utf8)))
			return try LatteRenaming(owners: LatteOwners(navigation: navigation), pages: LattePages(files: pages) { sources[$0] }).prepare(at: place.lowerBound, source: source, path: path)
		}
		func count(_ rename: LatteRename) -> [String: Int] { Dictionary(uniqueKeysWithValues: rename.places.map { (LatteNavigation.name(LatteNavigation.folder($0.key)) + "/" + LatteNavigation.name($0.key), $0.value.count) }) }
		for (text, path) in [("handleDelete", "app/presenters/ProductPresenter.php"), ("delete! $id", "app/templates/Product/show.latte"), ("delete!'); $this['", "app/presenters/ProductPresenter.php")] {
			let result = try XCTUnwrap(rename(text, path))
			XCTAssertEqual(count(result), ["presenters/ProductPresenter.php": 2, "Product/show.latte": 3])
			XCTAssertEqual(result.possible.map { "\(LatteNavigation.name($0.path)) \($0.reason)" }, ["ProductPresenter.php elsewhere", "ProductPresenter.php text", "a.js address", "ProductPresenter.php runTime"])
			let plan = try result.plan(to: text.hasPrefix("handle") ? "handleRemoveItem" : "removeItem")
			XCTAssertEqual([plan.text(replacing: "Delete"), plan.text(replacing: "delete"), plan.text(replacing: "delete", .address)], ["RemoveItem", "removeItem", "removeItem"])
			XCTAssertEqual(plan.moves, [:])
			XCTAssertThrowsError(try result.plan(to: text.hasPrefix("handle") ? "handleSort" : "sort")) { XCTAssertEqual($0 as? PHPRename.Refusal, .taken) }
		}
		let component = try XCTUnwrap(rename("handleDelete", "app/Grid.php"))
		XCTAssertEqual(count(component), ["app/Grid.php": 2, "app/Grid.latte": 2])
		XCTAssertTrue(component.possible.contains { $0.path == "app/templates/Product/show.latte" && $0.reason == .elsewhere })
		XCTAssertEqual(component.possible.filter { $0.path == "www/a.js" }.map(\.range), [29..<35])
		XCTAssertNil(try rename("handleDelete", "app/Queue.php"))
	}

	func testComponents() throws {
		let sources = [
			"app/templates/Product/show.latte": "{control grid}{control grid:footer, 1}{control grid-paginator}{link grid-delete!}{link grid-paginator-next!}{form grid}{/form}<form n:name=\"grid\"></form><input n:name=\"grid\">{$control['grid']->x}{$presenter['grid']}{control $grid}",
			"app/templates/Order/show.latte": "{control grid}{link grid-delete!}",
			"app/presenters/ProductPresenter.php": "<?php namespace App; class ProductPresenter extends \\Nette\\Application\\UI\\Presenter { function renderShow() { $this['grid']->x(); $this->getComponent('grid-paginator'); $this->link('grid-delete!'); $form['grid']; $this->presenter['grid']; } protected function createComponentGrid() { return new Grid; } protected function createComponentOther(): Grid {} }",
			"app/presenters/OrderPresenter.php": "<?php namespace App; class OrderPresenter extends \\Nette\\Application\\UI\\Presenter { function renderShow() {} function createComponentGrid(): Orders {} }",
			"app/Grid.php": "<?php namespace App; class Grid extends \\Nette\\Application\\UI\\Control { function handleDelete() {} function createComponentPaginator(): Paginator {} function render() { $this['paginator']; } }",
			"app/Grid.latte": "{control paginator}{link paginator-next!}",
			"app/Paginator.php": "<?php namespace App; class Paginator extends \\Nette\\Application\\UI\\Control { function handleNext() {} }",
			"app/Orders.php": "<?php namespace App; class Orders extends \\Nette\\Application\\UI\\Control { function handleDelete() {} }",
			"www/a.js": "'#snippet-grid-list'; '#snippet-grid'; '#frm-grid-name'; '?do=grid-paginator-next'; 'grid'",
		].mapValues { Array($0.utf8) }
		let index = PHPIndex(), pages = ["www/a.js"]
		for (path, source) in sources where path.hasSuffix(".php") { index.update(path, source: source) }
		func rename(_ text: String, _ path: String, _ offset: Int = 0) throws -> LatteRename {
			let navigation = LatteNavigation(files: Set(sources.keys).subtracting(pages), index: index) { sources[$0] }
			let source = sources[path] ?? [], place = try XCTUnwrap(source.firstRange(of: Array(text.utf8)))
			return try XCTUnwrap(LatteRenaming(owners: LatteOwners(navigation: navigation), pages: LattePages(files: pages) { sources[$0] }).prepare(at: place.lowerBound + offset, source: source, path: path))
		}
		func count(_ rename: LatteRename) -> [String: Int] { rename.places.mapValues(\.count) }
		for (text, path, offset) in [("createComponentGrid", "app/presenters/ProductPresenter.php", 3), ("grid:footer", "app/templates/Product/show.latte", 1), ("grid']->x", "app/presenters/ProductPresenter.php", 0)] {
			let result = try rename(text, path, offset)
			XCTAssertEqual(count(result), ["app/templates/Product/show.latte": 8, "app/presenters/ProductPresenter.php": 4])
			XCTAssertEqual(result.possible.map { "\($0.path) \($0.reason)" }, ["app/presenters/ProductPresenter.php elsewhere", "app/templates/Product/show.latte elsewhere"] + ["snippet", "form", "address"].map { "www/a.js " + $0 })
			XCTAssertThrowsError(try result.plan(to: text.hasPrefix("create") ? "createComponentOther" : "other")) { XCTAssertEqual($0 as? PHPRename.Refusal, .taken) }
			XCTAssertEqual(try result.plan(to: text.hasPrefix("create") ? "createComponentItemList" : "itemList").text(replacing: "Grid"), "ItemList")
		}
		XCTAssertEqual(try count(rename("createComponentPaginator", "app/Grid.php")), ["app/Grid.php": 2, "app/Grid.latte": 2, "app/templates/Product/show.latte": 2, "app/presenters/ProductPresenter.php": 1])
		// Links to a component change with its signal, as far as its class is known.
		let signal = try rename("handleDelete", "app/Grid.php")
		XCTAssertEqual(count(signal), ["app/Grid.php": 1, "app/templates/Product/show.latte": 1, "app/presenters/ProductPresenter.php": 1])
		XCTAssertEqual(signal.possible, [])
		XCTAssertEqual(try count(rename("handleNext", "app/Paginator.php")), ["app/Paginator.php": 1, "app/Grid.latte": 1, "app/templates/Product/show.latte": 1])
	}

	func testSnippetInScriptsAndStyles() throws {
		let sources = [
			"app/templates/Product/show.latte": "{snippet list}{/snippet}",
			"app/presenters/ProductPresenter.php": "<?php class ProductPresenter { function renderShow() { $this->redrawControl('list'); } }",
			"www/a.css": "#snippet--list { } #snippet--list-item { } #snippet-cart-list { }",
			"www/a.js": "$('#snippet--list'); el('snippet--' + name); 'my-snippet--list';" + String(repeating: " ", count: 10) + "\n" + String(repeating: "x", count: 3000) + " snippet--list",
		].mapValues { Array($0.utf8) }
		let index = PHPIndex(), navigation = LatteNavigation(files: ["app/templates/Product/show.latte", "app/presenters/ProductPresenter.php"], index: index) { sources[$0] }
		index.update("app/presenters/ProductPresenter.php", source: sources["app/presenters/ProductPresenter.php"] ?? [])
		let renaming = LatteRenaming(owners: LatteOwners(navigation: navigation), pages: LattePages(files: ["www/a.css", "www/a.js"]) { sources[$0] })
		let rename = try XCTUnwrap(renaming.prepare(at: 10, source: sources["app/templates/Product/show.latte"] ?? [], path: "app/templates/Product/show.latte"))
		XCTAssertEqual(rename.places.count, 2)
		XCTAssertEqual(rename.possible.map { "\($0.path) \($0.range) \($0.reason)" }, ["www/a.css 10..<14 snippet", "www/a.js 13..<17 snippet", "www/a.js 25..<34 runTime"])
	}

	func testChosenPlacesJoinTheEdit() {
		func range(_ line: Int, _ from: Int, _ to: Int) -> LSPRange { LSPRange(start: .init(line: line, character: from), end: .init(line: line, character: to)) }
		let url = URL(fileURLWithPath: "/p/a.php"), other = URL(fileURLWithPath: "/p/b.js")
		func possible(_ url: URL, _ range: LSPRange, _ isChangeable: Bool = true) -> WorkspaceEdit.Possible { .init(url: url, edit: TextEdit(range: range, newText: "detail"), expected: "show", note: "", isChangeable: isChangeable) }
		var edit = WorkspaceEdit(files: [.init(uri: url.absoluteString, version: nil, edits: [TextEdit(range: range(1, 5, 9), newText: "detail")], expected: "show")],
		                         moves: [.init(from: url, to: URL(fileURLWithPath: "/p/c.php"))])
		edit.possible = [possible(url, range(1, 20, 24)), possible(url, range(2, 0, 4)), possible(other, range(0, 0, 4)), possible(other, range(3, 0, 4), false)]
		let whole = edit.including(edit.possible.filter { $0.url == other })
		XCTAssertEqual(whole.files.map(\.edits.count), [1, 1])
		let left = whole.left([edit.possible[0], edit.possible[1]])
		XCTAssertEqual(left.map(\.range), [range(1, 22, 26), range(2, 0, 4)])
		XCTAssertEqual(left.first?.url?.lastPathComponent, "c.php")
	}
}
