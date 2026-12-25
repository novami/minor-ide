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
		var edits = plan.edits.mapValues { $0.map { ($0, LatteRename.Possible.Reason?.none) } }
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
