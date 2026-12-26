import XCTest
@testable import MinorIDE

final class PathMoveTests: XCTestCase {
	private let files = [
		"app/templates/Product/show.latte": "{include '../ban.latte'}{include 'row.latte', a: 1}{include './row.latte'}{include title}{include $file . 'row.latte'}",
		"app/templates/Product/row.latte": "{include '../Product/show.latte'}",
		"app/templates/ban.latte": "{include 'Product/row.latte'}",
		"app/Mailer.php": """
		<?php namespace App; class Mailer { function send($name) {
			$a = __DIR__ . '/templates/Product/row.latte'; $b = sprintf('%s/../app/templates/%s.latte', __DIR__, $name);
			$c = dirname(__DIR__) . "/app/templates/$name.latte"; $d = dirname(__FILE__) . '/../log/'; $e = 'Product'; $f = 'app/templates/Product';
			require_once sprintf('%s/../vendor/autoload.php', __DIR__);
		} }
		""",
		"app/config/common.neon": "includes:\n\t- local.neon\n\t- ../../tests/test.neon # local.neon\nsearch:\n\tin: %appDir%/templates\n\tlog: %appDir%/Product\n",
		"app/config/local.neon": "",
		"www/src/main.ts": "import Row from './parts/Row.vue'\nimport { x } from \"./parts/tool\"\nimport y from 'parts'\nconst z = () => import('@/parts/Row.vue')\n",
		"www/src/parts/Row.vue": "<script>import { x } from './tool'; import a from '../main'</script><style>a { background: url(../img/a.png) }</style>",
		"www/src/parts/tool.ts": "",
		"composer.json": "{\"autoload\": {\"psr-4\": {\"App\\\\\": \"app/\"}}}",
	]

	private func move(_ path: String, _ files: [String: String]? = nil) -> PathMove {
		let sources = (files ?? self.files).mapValues { Array($0.utf8) }, index = PHPIndex()
		for (path, source) in sources where path.hasSuffix(".php") { index.update(path, source: source) }
		let pages = sources.keys.filter { [".ts", ".vue", ".json", ".css"].contains(where: $0.hasSuffix) }
		return PathMove(path, code: sources.keys.filter { !pages.contains($0) }, pages: pages, index: index) { sources[$0] }
	}

	/// What changes in each file as `old → new`.
	private func changes(_ path: String, to target: String) throws -> [String: [String]] {
		try move(path).plan(to: target).edits.reduce(into: [:]) { result, item in
			let source = Array((files[item.key] ?? "").utf8)
			result[item.key] = item.value.map { String(decoding: source[Int($0.range.lowerBound)..<Int($0.range.upperBound)], as: UTF8.self) + " → " + $0.text }
		}
	}

	private func possible(_ path: String, to target: String) throws -> [String] {
		try move(path).plan(to: target).possible.map { change in
			let source = Array((files[change.place.path] ?? "").utf8)[Int(change.place.range.lowerBound)..<Int(change.place.range.upperBound)]
			return LatteNavigation.name(change.place.path) + " " + String(decoding: source, as: UTF8.self) + " → " + (change.text ?? "?")
		}
	}

	func testFileTakesItsPathsAlong() throws {
		XCTAssertEqual(try changes("app/templates/Product/show.latte", to: "app/templates/show.latte"), [
			"app/templates/Product/show.latte": ["../ban.latte → ban.latte", "row.latte → Product/row.latte", "./row.latte → ./Product/row.latte"],
			"app/templates/Product/row.latte": ["../Product/show.latte → ../show.latte"],
		])
	}

	func testFolder() throws {
		// Files that stay together keep their paths, unless they name the folder itself.
		XCTAssertEqual(try changes("app/templates/Product", to: "app/templates/Admin/Goods"), [
			"app/templates/Product/show.latte": ["../ban.latte → ../../ban.latte"],
			"app/templates/Product/row.latte": ["../Product/show.latte → show.latte"],
			"app/templates/ban.latte": ["Product/row.latte → Admin/Goods/row.latte"],
			"app/Mailer.php": ["/templates/Product/row.latte → /templates/Admin/Goods/row.latte"],
		])
		XCTAssertEqual(try possible("app/templates/Product", to: "app/templates/Goods"), [
			"Mailer.php app/templates/Product → app/templates/Goods", "Mailer.php /../app/templates/ → ?", "Mailer.php /app/templates/ → ?",
		])
	}

	func testPathsOfPHP() throws {
		XCTAssertEqual(try changes("app/Mailer.php", to: "app/mail/out/Mailer.php"), ["app/Mailer.php": [
			"/templates/Product/row.latte → /../../templates/Product/row.latte", "/../app/templates/ → /../../templates/", "/app/templates/ → /../templates/",
			"/../log/ → /../../../log/", "/../vendor/autoload.php → /../../../vendor/autoload.php",
		]])
		XCTAssertEqual(try changes("app", to: "src")["app/Mailer.php"], ["/../app/templates/ → /templates/", "/app/templates/ → /src/templates/"])
	}

	func testNEONAndSettings() throws {
		XCTAssertEqual(try changes("app/config/local.neon", to: "app/config/local/dev.neon"), ["app/config/common.neon": ["local.neon → local/dev.neon"]])
		XCTAssertEqual(try changes("app/config", to: "config"), ["app/config/common.neon": ["../../tests/test.neon → ../tests/test.neon"]])
		XCTAssertEqual(try possible("app/templates", to: "app/views").first { $0.contains("neon") }, "common.neon templates → views")
		XCTAssertEqual(try possible("app/templates", to: "views").first { $0.contains("neon") }, "common.neon templates → ?")
		XCTAssertTrue(try possible("app", to: "src").contains("composer.json app → src"))
	}

	func testImports() throws {
		XCTAssertEqual(try changes("www/src/parts/tool.ts", to: "www/src/lib/tools.ts"), [
			"www/src/main.ts": ["./parts/tool → ./lib/tools"], "www/src/parts/Row.vue": ["./tool → ../lib/tools"],
		])
		XCTAssertEqual(try changes("www/src/parts/Row.vue", to: "www/src/Row.vue"), [
			"www/src/main.ts": ["./parts/Row.vue → ./Row.vue"], "www/src/parts/Row.vue": ["./tool → ./parts/tool", "../main → ./main", "../img/a.png → ./img/a.png"],
		])
		XCTAssertEqual(try possible("www/src/parts/Row.vue", to: "www/src/Row.vue"), ["main.ts parts/Row.vue → Row.vue"])
	}

	func testRefusals() throws {
		let move = move("app/templates")
		for (target, refusal) in [("app/templates/x", PathMove.Refusal.intoItself), ("../x", .invalidPath), ("a//b", .invalidPath), ("", .invalidPath)] {
			XCTAssertThrowsError(try move.plan(to: target)) { XCTAssertEqual($0 as? PathMove.Refusal, refusal) }
		}
		XCTAssertTrue(try move.plan(to: "app/templates").edits.isEmpty)
	}

	func testWhatDoesNotFollow() {
		let files = ["app/Model/User.php": "<?php namespace App\\Model; class User {}", "app/Old.php": "<?php namespace Else; class Old {}"], index = PHPIndex()
		for (path, text) in files { index.update(path, source: Array(text.utf8)) }
		let rules = [PHPAutoload.Rule(prefix: "App", folder: "app")]
		XCTAssertEqual(PathMove.misplacedClasses(from: "app/Model", to: "app/Data", in: Array(files.keys), index, rules), 1)
		XCTAssertEqual(PathMove.misplacedClasses(from: "app/Old.php", to: "app/x/Old.php", in: Array(files.keys), index, rules), 0)
		let paths = ["app/presenters/ProductPresenter.php": "<?php", "app/templates/Product/show.latte": "{include 'row.latte'}", "app/templates/Product/row.latte": ""].mapValues { Array($0.utf8) }
		let owners = LatteOwners(navigation: LatteNavigation(files: Set(paths.keys), index: index) { paths[$0] })
		for (path, isParted) in [("app/templates", true), ("app", false), ("app/templates/Product/show.latte", true), ("app/templates/Product/row.latte", false), ("app/presenters", true)] {
			XCTAssertEqual(PathMove(path, code: Array(paths.keys), pages: [], index: index) { paths[$0] }.partsConvention(owners), isParted, path)
		}
	}
}
