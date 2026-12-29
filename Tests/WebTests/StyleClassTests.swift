import XCTest
@testable import MinorIDE

final class StyleClassTests: XCTestCase {
	private func names(_ text: String, _ kind: ClassNames.Kind) -> [String] {
		ClassNames(Array(text.utf8), kind: kind).names.map {
			switch $0.part {
			case .whole: $0.text
			case .start: $0.text + "*"
			case .end: "*" + $0.text
			case .middle: "*" + $0.text + "*"
			}
		}
	}

	func testReadsSelectors() {
		let css = """
		@import url(a.b.css);
		.btn, a.link:hover { color: rgb(1 2 3 / .5); background: url(x.png) } /* .not */
		@media (min-width: 40.5em) { .btn { margin: .5em } }
		.card .btn:not(.off) > i { content: ".no" }
		.md\\:flex { } @keyframes a { 0.5% { } }
		"""
		let sheet = StyleSheet(Array(css.utf8))
		XCTAssertEqual(sheet.names.map(\.name), ["btn", "link", "btn", "card", "btn", "off", "md:flex"])
		XCTAssertEqual(sheet.names.map(\.role), [.own, .styled, .conditional, .mentioned, .mentioned, .mentioned, .own])
		let scss = ".card { // .no\n &__title { &.big { } } .icon-#{$x} { } a { @extend .btn; } }"
		let nested = StyleSheet(Array(scss.utf8), lineComments: true)
		XCTAssertEqual(nested.names.map(\.name), ["card", "card__title", "big", "btn"])
		XCTAssertEqual(nested.names.map(\.role), [.own, .own, .styled, .extended])
	}

	func testReadsLatte() {
		XCTAssertEqual(names("<a class=\"btn {if $x}on{else}off{/if} icon-{$i} {$a ? 'b' : 'c'}\" title='class'>{* class=\"no\" *}", .latte), ["btn", "on", "off", "icon-*", "b", "c"])
		XCTAssertEqual(names("<i class=\"btn-{if $x}a{else}b{/if} z\">", .latte), ["btn-*", "*a", "*b", "z"])
		XCTAssertEqual(names("<a n:class=\"$i->on ? active, nav-item, 'alert-' . $t, ($d|days) < 0 ? late, $k === key ? x-y : 'z', !$a && !$b ? d-none, f($x, q)\">", .latte),
		               ["active", "nav-item", "alert-*", "late", "x-y", "z", "d-none"])
		XCTAssertEqual(names("{input a, class => 'form-control big', id => 'no'}{include 'x', class: $a ? wide}{Foo::class}", .latte), ["form-control", "big", "wide"])
	}

	func testReadsVueAndScripts() {
		XCTAssertEqual(names("<p class=\"a b\" :class=\"{ open: isOpen(x), 'near-full': y === 'no', plain }\" active-class=\"on\">", .vue), ["a", "b", "open", "near-full", "plain", "on"])
		XCTAssertEqual(names("<p :class=\"['r', `tone-${t}`, x === 'no' ? 'yes' : cls, { on: a }, m['no'], ['n'].includes(x) && 'q']\">", .vue), ["r", "tone-*", "yes", "on", "q"])
		let script = "el.classList.add('a', x ? 'b' : 'c'); el.className = 'd e'; q.querySelector<HTMLElement>('.f .g[href=\".no\"]'); $('.h'); set.add('no'); import './x.js'"
		XCTAssertEqual(names(script, .script), ["a", "b", "c", "d", "e", "f", "g", "h"])
		XCTAssertEqual(names("<script>\nel.classList.toggle('s')\n</script>\n<style>.t { }</style>", .vue), ["s"])
	}

	func testReadsPHP() {
		XCTAssertEqual(names("""
		<?php $a->setAttribute('class', 'btn big'); $h = '<a class="x y-' . $t . '">'; ['class' => $e::class]; ['class' => 'z']; Html::el('a class=w'); $b->class($x ? 'on' : null);
		?><p class="p <?= $q ?> r">
		""", .php), ["btn", "big", "x", "y-*", "z", "w", "on", "p", "r"])
	}

	func testFindsTheClassBeingWritten() {
		func written(_ text: String, _ kind: ClassNames.Kind) -> String? {
			let bytes = Array(text.utf8)
			return ClassNames.written(at: bytes.count, in: bytes, kind: kind).map { String(decoding: bytes[$0.range], as: UTF8.self) + ($0.isBare ? "!" : "") }
		}
		XCTAssertEqual(written("<a class=\"btn nav-i", .latte), "nav-i")
		XCTAssertEqual(written("<a class=\"", .html), "")
		XCTAssertNil(written("<a class=\"btn\" id=\"x", .html))
		XCTAssertNil(written("<a class=\"btn\">text", .html))
		XCTAssertEqual(written("<a n:class=\"$x ? act", .latte), "act!")
		XCTAssertNil(written("<a n:class=\"$x", .latte))
		XCTAssertNil(written("<a class=\"icon-{$ico", .latte))
		XCTAssertEqual(written("{input x, class => 'fo", .latte), "fo")
		XCTAssertEqual(written("<p :class=\"{ a: b, op", .vue), "op!")
		XCTAssertNil(written("<p :class=\"{ open: isO", .vue))
		XCTAssertEqual(written("<script>\nel.classList.add('x", .vue), "x")
	}

	func testFindsRulesAndUsages() {
		let files = [
			"a.css": ".btn { }\n.box .btn { }", "shared.css": ".tile { }", "vite.config.ts": "",
			"A.vue": "<template><p class=\"btn tile own\"/></template>\n<style scoped src=\"./shared.css\"></style>\n<style scoped>.own { } .btn i { } :deep(.inner) { }</style>",
			"B.vue": "<template><p class=\"own btn tile inner\"/></template>", "c.latte": "<a class=\"btn\">", "d.js": "$('.btn')",
		].mapValues { Array($0.utf8) }
		let index = StyleIndex(files: files.keys.sorted()) { files[$0] }
		func paths(_ name: String, _ from: String) -> [String] { index.definitions(of: ClassName(text: name, range: 0..<0), from: from).map(\.path) }
		XCTAssertEqual(paths("btn", "B.vue"), ["a.css"])
		XCTAssertEqual(paths("btn", "A.vue"), ["A.vue", "a.css"])
		XCTAssertEqual(paths("tile", "A.vue"), ["shared.css"])
		XCTAssertEqual(paths("tile", "B.vue"), [])
		XCTAssertEqual(paths("inner", "B.vue"), ["A.vue"])
		XCTAssertEqual(Set(index.classes(from: "A.vue").map(\.name)), ["tile", "own", "btn", "inner", "box"])
		XCTAssertEqual(index.classes(from: "B.vue").map(\.name), ["btn", "box", "inner"].sorted())
		XCTAssertEqual(Set(index.usages(of: "btn", from: "a.css").map(\.path)), ["a.css", "A.vue", "B.vue", "c.latte", "d.js"])
		XCTAssertEqual(Set(index.usages(of: "own", from: "A.vue").map(\.path)), ["A.vue"])
		XCTAssertEqual(Set(index.usages(of: "tile", from: "shared.css").map(\.path)), ["shared.css", "A.vue"])
	}

	func testOffersOnlyClassesThatMatchTheWholeName() {
		let range: JSONValue = ["start": ["line": 0, "character": 0], "end": ["line": 0, "character": 5]]
		var list = CompletionList(["items": .array(["btn-outline", "over"].map { ["label": .string($0), "textEdit": ["range": range, "newText": .string($0)]] })])
		XCTAssertEqual(list.filtered(by: "o") { _ in "btn-" }.count, 2)
		list.matchesRanges = true
		XCTAssertEqual(list.filtered(by: "o") { _ in "btn-" }, [0])
	}

	func testFindsStylesOfPackagesThatAreImported() {
		let files = [
			"web/main.ts": "import 'plain/dist/a.css'\nimport '@org/ui/theme.css'\nimport x from './local.css'", "web/own.scss": "@import \"boot/scss/boot\";\n.own { }",
			"web/page.html": "<p class=\"part\">",
			"web/node_modules/plain/dist/a.css": "@import './b.css'; .a { } .x .a { }", "web/node_modules/plain/dist/b.css": ".b { }", "web/node_modules/plain/c.css": ".unused { }",
			"web/node_modules/@org/ui/package.json": "{\"exports\": {\"./theme.css\": {\"default\": \"./dist/t.css\"}}}", "web/node_modules/@org/ui/dist/t.css": ".part { }",
			"web/node_modules/boot/package.json": "{\"style\": \"dist/boot.css\"}", "web/node_modules/boot/dist/boot.css": ".btn-primary { }",
		].mapValues { Array($0.utf8) }
		let own = files.keys.filter(StyleIndex.isOwn).sorted()
		let index = StyleIndex(files: own, packages: ["web"]) { files[$0] }
		XCTAssertEqual(index.classes(from: "web/page.html").map(\.name), ["own", "a", "b", "btn-primary", "part", "x"])
		XCTAssertEqual(index.usages(of: "a", from: "web/page.html").count, 1)
		XCTAssertEqual(index.definitions(of: ClassName(text: "part", range: 0..<0), from: "web/page.html").map(\.path), ["web/node_modules/@org/ui/dist/t.css"])
		XCTAssertEqual(StyleIndex(files: own) { files[$0] }.classes(from: "web/page.html").map(\.name), ["own"])
	}

	func testLooksForAPackageOnce() {
		var reads = 0, styles = PackageStyles(folders: [""]) { path in
			reads += 1
			return path == "node_modules/a/x.scss" ? Array(".a { }".utf8) : nil
		}
		for number in 0..<5 { styles.add(from: "\(number).vue", Array("@use 'a/x'; @use 'missing/y';".utf8)) }
		let once = reads
		styles.add(from: "last.vue", Array("@use 'a/x'; @use 'missing/y';".utf8))
		XCTAssertEqual(styles.found.map(\.path), ["node_modules/a/x.scss"])
		XCTAssertEqual(reads, once)
		XCTAssertLessThan(reads, 15)
	}
}
