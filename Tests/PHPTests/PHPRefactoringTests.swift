import Foundation
import XCTest
@testable import MinorIDE

/// The refactorings as an editor asks for them: the project's index, texts of files that are not
/// open and the edits.
@MainActor
final class PHPRefactoringTests: XCTestCase {
	func testRenameAndUsagesReachClosedFiles() async throws {
		let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("refactor-" + UUID().uuidString)
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let source = "<?php\nclass Animal {}\n"
		try Data(source.utf8).write(to: root.appendingPathComponent("Animal.php"))
		// Windows line endings: the editor would load other positions than those on disk.
		try Data("<?php\r\n\r\n$a = new Animal;\r\n".utf8).write(to: root.appendingPathComponent("use.php"))
		let project = Project(root: root, trust: ProjectTrust(storeURL: root.appendingPathComponent("trust.json")))
		defer { project.close() }
		let indexer = project.startPHPIndex()
		await withCheckedContinuation { done in indexer.whenIdle { done.resume() } }
		let doc = try FileDocument.load(root.appendingPathComponent("Animal.php"))
		let offset = try XCTUnwrap(source.range(of: "Animal")).lowerBound.utf16Offset(in: source)

		let usages = try XCTUnwrap(project.phpUsages(for: doc))
		let found = await usages(offset, doc.text.rope)
		XCTAssertEqual(Set(found.map(\.url.lastPathComponent)), ["Animal.php", "use.php"])

		let rename = try await XCTUnwrap(project.phpRename(for: doc))(offset, doc.text.rope)
		XCTAssertEqual(rename.name, "Animal")
		let edit = try await rename.edit("Cat")
		let file = try XCTUnwrap(edit?.files.first { $0.uri.hasSuffix("use.php") })
		XCTAssertEqual(file.edits.map(\.newText), ["Cat"])
		XCTAssertEqual(file.edits.first?.range.start.line, 2)
		XCTAssertEqual(file.edits.first?.range.start.character, 9)

		// A refusal comes as an error that can be shown.
		do {
			_ = try await rename.edit("1x")
			XCTFail("an invalid name")
		} catch let error as RPCError {
			XCTAssertFalse(error.message.isEmpty)
		}
	}

	/// The file of a class takes the class along when it is renamed or moved in the project tree.
	func testClassFollowsItsFile() async throws {
		let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("refactor-" + UUID().uuidString)
		defer { try? FileManager.default.removeItem(at: root) }
		func write(_ path: String, _ text: String) throws {
			let url = root.appendingPathComponent(path)
			try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
			try Data(text.utf8).write(to: url)
		}
		try write("composer.json", #"{"autoload": {"psr-4": {"App\\": "app/"}}}"#)
		try write("app/Model/User.php", "<?php\r\nnamespace App\\Model;\r\n\r\nclass User { /** @return User */ function a() { return new User; } }\r\n")
		try write("app/Main.php", "<?php\r\nnamespace App;\r\n\r\nuse App\\Model\\User;\r\n\r\nrequire __DIR__ . '/Model/User.php';\r\n$a = new User;\r\n")
		try write("app/Model/Taken.php", "<?php\nnamespace App\\Model;\n\nclass Taken {}\n")
		let project = Project(root: root, trust: ProjectTrust(storeURL: root.appendingPathComponent("trust.json")))
		defer { project.close() }
		let file = root.appendingPathComponent("app/Model/User.php")
		func changes(_ url: URL, _ target: String?, _ text: String) async throws -> [String: [String]] {
			let move = try XCTUnwrap(project.pathMove(of: url, to: target))
			let edit = try await move(0, Rope(bytes: [])).edit(text)
			return try XCTUnwrap(edit).files.reduce(into: [:]) { $0[URL(string: $1.uri)?.lastPathComponent ?? ""] = $1.edits.map { "\($0.range.start.line):\($0.range.start.character) \($0.newText)" } }
		}
		// Nothing has opened a PHP file before, so the move itself waits for the index.
		let moved = try await changes(file, "app/Model/User.php", "app/Core/User.php")
		XCTAssertEqual(moved, ["User.php": ["1:10 App\\Core"], "Main.php": ["3:4 App\\Core\\User", "5:19 /Core/User.php"]])
		let renamed = try await changes(file, nil, "Person.php")
		XCTAssertEqual(renamed, ["User.php": ["3:6 Person", "3:25 Person", "3:59 Person"], "Main.php": ["3:14 Person", "5:19 /Model/Person.php", "6:9 Person"]])
		// To another folder with another name at once.
		let both = try await changes(file, "app/Model/User.php", "app/Core/Person.php")
		XCTAssertEqual(both, ["User.php": ["1:10 App\\Core", "3:6 Person", "3:25 Person", "3:59 Person"], "Main.php": ["3:4 App\\Core\\Person", "5:19 /Core/Person.php", "6:9 Person"]])
		let outside = try await changes(file, "app/Model/User.php", "bin/Person.php")
		XCTAssertEqual(outside["Main.php"], ["3:14 Person", "5:19 /../bin/Person.php", "6:9 Person"])
		// Not a name of a class, so only the file changes.
		let other = try await changes(file, nil, "User.old.php")
		XCTAssertEqual(other, ["Main.php": ["5:19 /Model/User.old.php"]])
		do {
			_ = try await changes(file, nil, "Taken.php")
			XCTFail("a taken name")
		} catch let error as RPCError {
			XCTAssertFalse(error.message.isEmpty)
		}
	}

	/// The class of a presenter takes its links and templates along, from the editor and from the project tree.
	func testPresenterWithItsTemplates() async throws {
		let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("refactor-" + UUID().uuidString)
		defer { try? FileManager.default.removeItem(at: root) }
		let files = [
			"app/presenters/ProductPresenter.php": "<?php\nclass ProductPresenter extends P { function renderShow() { $this->redirect('Product:show'); } }\n",
			"app/templates/Product/show.latte": "{link Product:show}{include 'row.latte'}{include '../Order/show.latte'}",
			"app/templates/Product/row.latte": "",
			"app/templates/Order/show.latte": "{include '../Product/row.latte'}{link Product:}",
			"app/config.neon": "- addResource(Product)\n- ProductPresenter\n",
		]
		for (path, text) in files {
			let url = root.appendingPathComponent(path)
			try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
			try Data(text.utf8).write(to: url)
		}
		let project = Project(root: root, trust: ProjectTrust(storeURL: root.appendingPathComponent("trust.json")))
		defer { project.close() }
		let file = root.appendingPathComponent("app/presenters/ProductPresenter.php"), source = try XCTUnwrap(files["app/presenters/ProductPresenter.php"])
		let doc = try FileDocument.load(file)
		let inTree = try await XCTUnwrap(project.pathMove(of: file))(0, Rope(bytes: [])), inEditor = try await XCTUnwrap(project.phpRename(for: doc))(15, Rope(bytes: Array(source.utf8)))
		for (prepared, name) in [(inTree, "GoodsPresenter.php"), (inEditor, "GoodsPresenter")] {
			let found = try await prepared.edit(name), edit = try XCTUnwrap(found)
			XCTAssertEqual(edit.moves.map { $0.to.path.dropFirst(root.path.count + 1) }.sorted(), ["app/presenters/GoodsPresenter.php", "app/templates/Goods"])
			XCTAssertEqual(edit.files.reduce(into: [:]) { $0[String(URL(string: $1.uri)?.path.dropFirst(root.path.count + 1) ?? "")] = $1.edits.map { "\($0.range.start.line):\($0.range.start.character) \($0.newText)" } }, [
				"app/presenters/ProductPresenter.php": ["1:6 GoodsPresenter", "1:76 Goods"], "app/templates/Product/show.latte": ["0:6 Goods"],
				"app/templates/Order/show.latte": ["0:10 ../Goods/row.latte", "0:38 Goods"],
			])
			XCTAssertEqual(edit.possible.map { $0.expected + " " + $0.edit.newText }, ["ProductPresenter GoodsPresenter", "Product Goods"])
		}
		// Moved elsewhere at the same time, its templates are not looked for there.
		let moved = try await XCTUnwrap(project.pathMove(of: file, to: "app/x/GoodsPresenter.php"))(0, Rope(bytes: [])).edit("app/x/GoodsPresenter.php")
		XCTAssertEqual(moved?.moves.count, 1)
		// The name is taken by a folder of templates.
		do {
			_ = try await inEditor.edit("OrderPresenter")
			XCTFail("taken templates")
		} catch let error as RPCError {
			XCTAssertFalse(error.message.isEmpty)
		}
	}

	/// A folder of a module and a class moved out of it change the links by the settings of Nette.
	func testModuleOfPresenters() async throws {
		let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("refactor-" + UUID().uuidString)
		defer { try? FileManager.default.removeItem(at: root) }
		let files = [
			"composer.json": #"{"autoload": {"psr-4": {"App\\": "app/"}}}"#,
			"config/common.neon": "application:\n\tmapping: App\\UI\\*\\**Presenter\n",
			"app/UI/Admin/Product/ProductPresenter.php": "<?php\nnamespace App\\UI\\Admin\\Product;\n\nclass ProductPresenter extends \\P { function a() { $this->redirect('Order:list'); } }\n",
			"app/UI/Admin/Product/show.latte": "{link :Admin:Order:list}",
			"app/UI/Admin/Order/OrderPresenter.php": "<?php\nnamespace App\\UI\\Admin\\Order;\n\nclass OrderPresenter extends \\P {}\n",
			"app/UI/Home/HomePresenter.php": "<?php\nnamespace App\\UI\\Home;\n\nclass HomePresenter extends \\P { function a() { $this->redirect('Admin:Product:show'); } }\n",
		]
		for (path, text) in files {
			let url = root.appendingPathComponent(path)
			try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
			try Data(text.utf8).write(to: url)
		}
		let project = Project(root: root, trust: ProjectTrust(storeURL: root.appendingPathComponent("trust.json")))
		defer { project.close() }
		func texts(_ edit: WorkspaceEdit?) -> [String: [String]] {
			(edit?.files ?? []).reduce(into: [:]) { $0[URL(string: $1.uri)?.lastPathComponent ?? ""] = $1.edits.map(\.newText) }
		}
		let folder = try await XCTUnwrap(project.pathMove(of: root.appendingPathComponent("app/UI/Admin")))(0, Rope(bytes: [])).edit("Back")
		XCTAssertEqual(texts(folder), ["ProductPresenter.php": ["App\\UI\\Back\\Product"], "OrderPresenter.php": ["App\\UI\\Back\\Order"], "show.latte": [":Back:Order"], "HomePresenter.php": ["Back:Product"]])
		XCTAssertEqual(folder?.remarks.contains(Strings.codeActions.presenterMapping), false)
		// The folder is a part of the name too, which this one cannot be.
		let lost = try await XCTUnwrap(project.pathMove(of: root.appendingPathComponent("app/UI/Admin/Product")))(0, Rope(bytes: [])).edit("goods-old")
		XCTAssertEqual(lost?.moves.count, 1)

		let file = root.appendingPathComponent("app/UI/Admin/Product/ProductPresenter.php"), source = try XCTUnwrap(files["app/UI/Admin/Product/ProductPresenter.php"])
		let caret = try XCTUnwrap(source.range(of: "ProductPresenter")).lowerBound.utf16Offset(in: source) + 1
		let moved = try await XCTUnwrap(project.phpMoveClass(for: FileDocument.load(file)))(caret, Rope(bytes: Array(source.utf8))).edit("App\\UI\\Product")
		XCTAssertEqual(texts(moved), ["ProductPresenter.php": ["App\\UI\\Product", "Admin:Order"], "HomePresenter.php": ["Product"]])
	}

	/// A presenter in a folder of its name changes with the folder, asked from any of them, also where Composer does not find classes by folders.
	func testPresenterInItsFolder() async throws {
		let presenter = "app/UI/Product/ProductPresenter.php", files = [
			"config/common.neon": "application:\n\tmapping: App\\UI\\*\\**Presenter\nservices:\n\t- App\\UI\\Product\\ProductForm\n",
			presenter: "<?php\nnamespace App\\UI\\Product;\n\nclass ProductPresenter extends \\P { function a(ProductForm $f) { $this->redirect('Product:show'); } }\n",
			"app/UI/Product/ProductForm.php": "<?php\nnamespace App\\UI\\Product;\n\nclass ProductForm {}\n",
			"app/UI/Product/show.latte": "{link show}{link Product:}{include '../Home/menu.latte'}",
			"app/UI/Home/HomePresenter.php": "<?php\nnamespace App\\UI\\Home;\n\nuse App\\UI\\Product\\ProductPresenter;\n\nclass HomePresenter extends \\P { function a() { $this->redirect('Product:show'); ProductPresenter::x(); } }\n",
			"app/UI/Home/menu.latte": "{include '../Product/show.latte'}",
			"app/UI/Menu/MenuPresenter.php": "<?php\nnamespace App\\UI\\Menu;\n\nclass MenuPresenter extends \\P {}\n",
			"app/UI/templates/Menu/show.latte": "",
			"app/UI/Shop/ShopPresenter.php": "<?php\nnamespace App\\UI\\Shop;\n\nclass ShopPresenter extends \\P {}\n",
			"app/UI/Shop/Cart/CartPresenter.php": "<?php\nnamespace App\\UI\\Shop\\Cart;\n\nclass CartPresenter extends \\P {}\n",
		]
		for composer in [#"{"autoload": {"psr-4": {"App\\": "app/"}}}"#, "{}"] {
			let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("refactor-" + UUID().uuidString)
			defer { try? FileManager.default.removeItem(at: root) }
			for (path, text) in files.merging(["composer.json": composer], uniquingKeysWith: { $1 }) {
				let url = root.appendingPathComponent(path)
				try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
				try Data(text.utf8).write(to: url)
			}
			let project = Project(root: root, trust: ProjectTrust(storeURL: root.appendingPathComponent("trust.json")))
			defer { project.close() }
			let file = root.appendingPathComponent(presenter), source = try XCTUnwrap(files[presenter]), none = Rope(bytes: [])
			let caret = try XCTUnwrap(source.range(of: "ProductPresenter")).lowerBound.utf16Offset(in: source) + 1
			let inTree = try await XCTUnwrap(project.pathMove(of: file))(0, none), ofFolder = try await XCTUnwrap(project.pathMove(of: file.deletingLastPathComponent()))(0, none)
			let inEditor = try await XCTUnwrap(project.phpRename(for: FileDocument.load(file)))(caret, Rope(bytes: Array(source.utf8)))
			for (prepared, name) in [(inTree, "GoodsPresenter.php"), (ofFolder, "Goods"), (inEditor, "GoodsPresenter")] {
				let found = try await prepared.edit(name), edit = try XCTUnwrap(found)
				XCTAssertEqual(edit.moves.map { $0.to.path.dropFirst(root.path.count + 1) }, ["app/UI/Goods", "app/UI/Goods/GoodsPresenter.php"])
				XCTAssertEqual(edit.files.reduce(into: [:]) { $0[URL(string: $1.uri)?.lastPathComponent ?? ""] = $1.edits.map(\.newText) }, [
					"common.neon": ["App\\UI\\Goods\\ProductForm"], "ProductPresenter.php": ["App\\UI\\Goods", "GoodsPresenter", "Goods"], "ProductForm.php": ["App\\UI\\Goods"],
					"show.latte": ["Goods"], "HomePresenter.php": ["App\\UI\\Goods\\GoodsPresenter", "Goods", "GoodsPresenter"], "menu.latte": ["../Goods/show.latte"],
				], composer + name)
				let remarks = [Strings.codeActions.presenterFolder(name: "Product"), Strings.codeActions.presenterMapping]
				XCTAssertFalse(edit.remarks.contains(where: remarks.contains))
			}
			// The folder is also a module, so it stays.
			let shop = try await XCTUnwrap(project.pathMove(of: root.appendingPathComponent("app/UI/Shop/ShopPresenter.php")))(0, none).edit("StorePresenter.php")
			XCTAssertEqual(shop?.moves.count, 1)
			XCTAssertEqual(shop?.remarks.contains(Strings.codeActions.presenterFolder(name: "Shop")), true)
			// Its templates are elsewhere, so nothing of the folder changes the class.
			let menu = try await XCTUnwrap(project.pathMove(of: root.appendingPathComponent("app/UI/Menu/MenuPresenter.php")))(0, none).edit("BoardPresenter.php")
			XCTAssertEqual(menu?.files.flatMap(\.edits).map(\.newText), ["BoardPresenter"])
			XCTAssertEqual(menu?.moves.count, 2)
			let ofMenu = try await XCTUnwrap(project.pathMove(of: root.appendingPathComponent("app/UI/Menu")))(0, none).edit("Board")
			XCTAssertEqual(ofMenu?.files.flatMap(\.edits).map(\.newText), composer == "{}" ? [] : ["App\\UI\\Board"])
			// A word of PHP is not made a namespace.
			let word = try await inEditor.edit("ListPresenter")
			XCTAssertEqual(word?.moves.map(\.to.lastPathComponent), ["ListPresenter.php"])
			XCTAssertEqual(word?.remarks.contains(Strings.codeActions.presenterFolder(name: "Product")), true)
			// Another presenter has the name.
			do {
				_ = try await inEditor.edit("HomePresenter")
				XCTFail("a taken name")
			} catch let error as RPCError {
				XCTAssertFalse(error.message.isEmpty)
			}
		}
	}
}
