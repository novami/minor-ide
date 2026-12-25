import XCTest
@testable import MinorIDE

final class LatteRenameTests: XCTestCase {
	private let files = [
		"app/templates/@layout.latte": "{ifset title}{include title}{/ifset}{include #content}<div n:ifset=\"title, block menu\">{include menu}</div>{if hasBlock('title')}{/if}",
		"app/templates/Product/show.latte": "{block title}A{/block title}{block content}{snippet title}{/snippet}{include 'row.latte', a: 1}{include card from 'cards.latte'}{$price|money}{/block}",
		"app/templates/Product/edit.latte": "{block content|trim}<b n:block=\"title\"></b>{/block}{embed 'box.latte'}{block card}{include card}{/block}{/embed}{define card}{/define}{include card}",
		"app/templates/Product/row.latte": "{varType int|money $a}{if ($a|Money:2) > 1}{='a|money'}{$a|upper|money}{/if}",
		"app/templates/Product/cards.latte": "{layout none}{define card}{/define}",
		"app/templates/Product/box.latte": "{layout none}{block card}{/block}",
		"app/templates/Admin/@layout.latte": "{layout none}{block title}{/block}",
		"app/templates/Mails/title.latte": "{layout none}{include '../Product/row.latte'}{include $file . 'row.latte'}",
		"app/presenters/ProductPresenter.php": """
		<?php namespace App; class ProductPresenter extends \\Nette\\Application\\UI\\Presenter {
			function handleX() { $this->redrawControl('title'); $this['grid']->redrawControl('title'); }
			function renderShow() {} function renderEdit() {}
		}
		""",
		"app/Setup.php": """
		<?php namespace App; class Setup {
			function add($latte) { $latte->addFilter('money', fn($a) => $a); $latte->addFilter('other', fn($a) => $a); $latte->invokeFilter('money', [1]); }
			function send($latte) { $latte->renderToString(__DIR__ . '/templates/Product/row.latte'); $x = "$latte->row.latte"; }
		}
		""",
		"app/config.neon": "file: row.latte",
	]

	private func prepare(_ text: String, in path: String, offset: Int = 0) throws -> LatteRename? {
		let sources = files.mapValues { Array($0.utf8) }, index = PHPIndex()
		for (path, source) in sources where path.hasSuffix(".php") { index.update(path, source: source) }
		let owners = LatteOwners(navigation: LatteNavigation(files: Set(files.keys), index: index) { sources[$0] })
		let source = try XCTUnwrap(sources[path]), place = try XCTUnwrap(source.firstRange(of: Array(text.utf8)))
		return try LatteRenaming(owners: owners).prepare(at: place.lowerBound + offset, source: source, path: path)
	}

	/// The files as they read after the rename, only those that change.
	private func changed(_ rename: LatteRename?, to name: String) throws -> [String: String] {
		let plan = try XCTUnwrap(rename).plan(to: name)
		return Dictionary(uniqueKeysWithValues: plan.edits.map { path, ranges in
			var source = Array((files[path] ?? "").utf8)
			for range in ranges.sorted(by: { $0.lowerBound > $1.lowerBound }) { source.replaceSubrange(Int(range.lowerBound)..<Int(range.upperBound), with: Array(plan.name.utf8)) }
			return (LatteNavigation.name(LatteNavigation.folder(path)) + "/" + LatteNavigation.name(path), String(decoding: source, as: UTF8.self))
		})
	}

	func testBlockInLayoutAndPages() throws {
		let rename = try prepare("title}A", in: "app/templates/Product/show.latte")
		let result = try changed(rename, to: "heading")
		XCTAssertEqual(result.keys.sorted(), ["Product/edit.latte", "Product/show.latte", "templates/@layout.latte"])
		XCTAssertEqual(result["templates/@layout.latte"], "{ifset heading}{include heading}{/ifset}{include #content}<div n:ifset=\"heading, block menu\">{include menu}</div>{if hasBlock('heading')}{/if}")
		XCTAssertEqual(result["Product/show.latte"]?.hasPrefix("{block heading}A{/block heading}{block content}{snippet title}"), true)
		XCTAssertEqual(rename?.possible, [])
		XCTAssertThrowsError(try rename?.plan(to: "content")) { XCTAssertEqual($0 as? PHPRename.Refusal, .taken) }
		XCTAssertThrowsError(try rename?.plan(to: "this")) { XCTAssertEqual($0 as? PHPRename.Refusal, .invalidName) }
	}

	func testBlocksOfOneNameStayApart() throws {
		XCTAssertEqual(try changed(prepare("card}{/define}{include", in: "app/templates/Product/edit.latte"), to: "tile"), [
			"Product/edit.latte": "{block content|trim}<b n:block=\"title\"></b>{/block}{embed 'box.latte'}{block card}{include card}{/block}{/embed}{define tile}{/define}{include tile}",
		])
		XCTAssertEqual(try changed(prepare("card}{include", in: "app/templates/Product/edit.latte"), to: "tile"), [
			"Product/box.latte": "{layout none}{block tile}{/block}",
			"Product/edit.latte": "{block content|trim}<b n:block=\"title\"></b>{/block}{embed 'box.latte'}{block tile}{include tile}{/block}{/embed}{define card}{/define}{include card}",
		])
		XCTAssertEqual(try changed(prepare("card from", in: "app/templates/Product/show.latte"), to: "tile").keys.sorted(), ["Product/cards.latte", "Product/show.latte"])
	}

	func testSnippet() throws {
		let rename = try prepare("title}{/snippet", in: "app/templates/Product/show.latte"), result = try changed(rename, to: "list")
		XCTAssertEqual(result.keys.sorted(), ["Product/show.latte", "presenters/ProductPresenter.php"])
		XCTAssertEqual(result["presenters/ProductPresenter.php"]?.contains("$this->redrawControl('list'); $this['grid']->redrawControl('title')"), true)
		XCTAssertEqual(rename?.possible.map(\.reason), [.elsewhere])
	}

	func testFilter() throws {
		for (text, path) in [("money}{/block", "app/templates/Product/show.latte"), ("money', fn", "app/Setup.php")] {
			let rename = try prepare(text, in: path), result = try changed(rename, to: "price")
			XCTAssertEqual(result.keys.sorted(), ["Product/row.latte", "Product/show.latte", "app/Setup.php"])
			XCTAssertEqual(result["Product/row.latte"], "{varType int|money $a}{if ($a|price:2) > 1}{='a|money'}{$a|upper|price}{/if}")
			XCTAssertEqual(result["app/Setup.php"]?.contains("addFilter('price', fn($a) => $a); $latte->addFilter('other', fn($a) => $a); $latte->invokeFilter('price'"), true)
			XCTAssertThrowsError(try rename?.plan(to: "Upper")) { XCTAssertEqual($0 as? PHPRename.Refusal, .taken) }
		}
		XCTAssertThrowsError(try prepare("upper", in: "app/templates/Product/row.latte")) { XCTAssertEqual($0 as? PHPRename.Refusal, .outsideProject) }
	}

	func testFilesFoundByTheirName() throws {
		let index = PHPIndex(), sources = files.mapValues { Array($0.utf8) }
		for (path, source) in sources where path.hasSuffix(".php") { index.update(path, source: source) }
		let renaming = LatteRenaming(owners: LatteOwners(navigation: LatteNavigation(files: Set(files.keys), index: index) { sources[$0] }))
		XCTAssertTrue(renaming.rename(file: "app/templates/Product/show.latte").isConvention)
		XCTAssertTrue(renaming.rename(file: "app/templates/@layout.latte").isConvention)
		XCTAssertFalse(renaming.rename(file: "app/templates/Product/row.latte").isConvention)
	}

	func testFile() throws {
		for (text, path) in [("row.latte', a", "app/templates/Product/show.latte"), ("/row.latte'", "app/Setup.php")] {
			let rename = try prepare(text, in: path, offset: 2), result = try changed(rename, to: "line")
			XCTAssertEqual(result.keys.sorted(), ["Mails/title.latte", "Product/show.latte", "app/Setup.php"])
			XCTAssertEqual(result["Mails/title.latte"], "{layout none}{include '../Product/line.latte'}{include $file . 'row.latte'}")
			XCTAssertEqual(result["app/Setup.php"]?.contains("'/templates/Product/line.latte'"), true)
			XCTAssertEqual(try rename?.plan(to: "line").moves, ["app/templates/Product/row.latte": "app/templates/Product/line.latte"])
			// The one made at run time, the one with a variable and the one in NEON.
			XCTAssertEqual(rename?.possible.count, 3)
			XCTAssertThrowsError(try rename?.plan(to: "box.latte")) { XCTAssertEqual($0 as? PHPRename.Refusal, .taken) }
			XCTAssertThrowsError(try rename?.plan(to: "../box")) { XCTAssertEqual($0 as? PHPRename.Refusal, .invalidName) }
		}
	}
}
