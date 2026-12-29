import XCTest
@testable import MinorIDE

final class ClassRenameTests: XCTestCase {
	private func prepare(_ name: String, from path: String, in files: [String: String], packages: [String] = []) throws -> ClassRename {
		try StyleIndex(files: files.keys.filter(StyleIndex.isOwn).sorted(), packages: packages) { files[$0].map { Array($0.utf8) } }.rename(name, from: path)
	}

	/// The files that change, as they will be. With `all` also the places that are only offered.
	private func renamed(_ name: String, to new: String, from path: String, in files: [String: String], packages: [String] = [], all: Bool = false) throws -> [String: String] {
		let rename = try prepare(name, from: path, in: files, packages: packages), plan = try rename.plan(to: new)
		var edits = plan.edits
		for (place, text) in zip(rename.possible, plan.possible) where all {
			if let text { edits[place.path, default: []].append(.init(range: Int(place.range.lowerBound)..<Int(place.range.upperBound), text: text)) }
		}
		return Dictionary(uniqueKeysWithValues: edits.map { file, edits in
			var bytes = Array((files[file] ?? "").utf8)
			for edit in edits.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) { bytes.replaceSubrange(edit.range, with: Array(edit.text.utf8)) }
			return (file, String(decoding: bytes, as: UTF8.self))
		})
	}

	func testRenamesInAllLanguages() throws {
		let files = [
			"a.css": ".btn, a.btn:hover { } .btn-big { } /* .btn */", "b.scss": ".x { @extend .btn; }", "p.latte": "<a class=\"btn btn-big\" n:class=\"$x ? btn : 'btn'\">{input a, class => 'btn'}",
			"C.vue": "<p :class=\"{ btn: x, 'btn-big': y }\"/><p :class=\"{ btn }\"/><p :class='{ btn: x }'/>", "s.js": "a.classList.add('btn'); QSA('.btn .x'); let btn = 'btn'",
			"q.php": "<?php $a->setAttribute('class', 'btn big'); $b['btn']; $class = 'btn';",
		]
		XCTAssertEqual(try renamed("btn", to: "my-btn", from: "a.css", in: files), [
			"a.css": ".my-btn, a.my-btn:hover { } .btn-big { } /* .btn */", "b.scss": ".x { @extend .my-btn; }",
			"p.latte": "<a class=\"my-btn btn-big\" n:class=\"$x ? my-btn : 'my-btn'\">{input a, class => 'my-btn'}",
			"C.vue": "<p :class=\"{ 'my-btn': x, 'btn-big': y }\"/><p :class=\"{ 'my-btn': btn }\"/><p :class='{ \"my-btn\": x }'/>",
			"s.js": "a.classList.add('my-btn'); QSA('.my-btn .x'); let btn = 'btn'", "q.php": "<?php $a->setAttribute('class', 'my-btn big'); $b['btn']; $class = 'btn';",
		])
		let all = try renamed("btn", to: "tlac", from: "a.css", in: files, all: true)
		XCTAssertEqual(all["a.css"], ".tlac, a.tlac:hover { } .btn-big { } /* .tlac */")
		XCTAssertEqual(all["q.php"], "<?php $a->setAttribute('class', 'tlac big'); $b['btn']; $class = 'tlac';")
	}

	func testNestedNamesChangeTogether() throws {
		let files = ["a.scss": ".card { &__title { &--big { } } &-#{$s} { } } .card__title { }", "p.html": "<p class=\"card card__title card__title--big card-sm\">", "q.latte": "<p class=\"card-{$s}\">"]
		XCTAssertEqual(try renamed("card", to: "tile", from: "a.scss", in: files), [
			"a.scss": ".tile { &__title { &--big { } } &-#{$s} { } } .tile__title { }", "p.html": "<p class=\"tile tile__title tile__title--big card-sm\">",
		])
		XCTAssertEqual(try prepare("card", from: "a.scss", in: files).possible.map { "\($0.path) \($0.reason)" }, ["a.scss runTime", "q.latte runTime"])
		XCTAssertEqual(try renamed("card__title", to: "card__name", from: "p.html", in: files), [
			"a.scss": ".card { &__name { &--big { } } &-#{$s} { } } .card__name { }", "p.html": "<p class=\"card card__name card__name--big card-sm\">",
		])
		XCTAssertThrowsError(try renamed("card__title", to: "name", from: "p.html", in: files)) { XCTAssertEqual($0 as? ClassRename.Nested, .init(parent: "card")) }
		// One rule makes both.
		let two = ["a.scss": ".a, .b { &-x { } }", "p.html": "<p class=\"a-x b-x\">"]
		XCTAssertEqual(try renamed("a-x", to: "a-y", from: "p.html", in: two), ["a.scss": ".a, .b { &-y { } }", "p.html": "<p class=\"a-y b-y\">"])
	}

	func testScopedStylesStayInTheirComponents() throws {
		var files = [
			"A.vue": "<template><p class=\"own\"/></template><style scoped src=\"./s.css\"></style>", "B.vue": "<template><p class=\"own\"/></template><style scoped src=\"./s.css\"></style><style scoped>.own i { }</style>",
			"C.vue": "<template><p class=\"own\"/></template><style scoped>.own { }</style>", "D.vue": "<template><p class=\"own\"/></template>", "s.css": ".own { }",
		]
		XCTAssertEqual(Set(try renamed("own", to: "mine", from: "A.vue", in: files).keys), ["A.vue", "B.vue", "s.css"])
		XCTAssertEqual(Set(try renamed("own", to: "mine", from: "C.vue", in: files).keys), ["C.vue"])
		XCTAssertEqual(Set(try renamed("own", to: "mine", from: "D.vue", in: files).keys), ["D.vue"])
		files["all.css"] = ".own { }"
		XCTAssertEqual(Set(try renamed("own", to: "mine", from: "C.vue", in: files).keys), Set(files.keys))
	}

	func testRefusesNamesThatCannotBe() throws {
		let files = [
			"a.css": ".a { } .over { }", "p.html": "<p class=\"a hook over pack\">", "m.js": "import 'pkg/x.css'", "lib.min.css": ".min { } .a { }",
			"node_modules/pkg/x.css": ".pack { } .over { }",
		]
		func refusal(_ name: String, _ new: String) -> PHPRename.Refusal? {
			do { _ = try renamed(name, to: new, from: "p.html", in: files, packages: [""]) } catch { return error as? PHPRename.Refusal }
			return nil
		}
		XCTAssertEqual(["over", "hook", "pack", "min"].map { refusal("a", $0) }, [.taken, .taken, .taken, .taken])
		XCTAssertEqual(["", "1a", "-1", "a b", "a:b", "-"].map { refusal("a", $0) }, Array(repeating: .invalidName, count: 6))
		XCTAssertEqual(refusal("pack", "x"), .outsideProject)
		XCTAssertNil(refusal("hook", ".x"))
		XCTAssertEqual(try prepare("over", from: "p.html", in: files, packages: [""]).unchanged, ["node_modules/pkg/x.css"])
		XCTAssertEqual(try prepare("a", from: "p.html", in: files).unchanged, ["lib.min.css"])
	}

	func testOffersTextThatMayBeTheClass() throws {
		let files = [
			"a.scss": ".nav-item { } #nav-item { } // nav-item", "p.latte": "<p class=\"nav-item\" id=\"nav-item\">nav-items {include 'nav-item.latte'}",
			"s.ts": "const selected = '.nav-item'; const name = x ? 'nav-item' : ''; $style.title",
		]
		XCTAssertEqual(try renamed("nav-item", to: "item", from: "a.scss", in: files, all: true), [
			"a.scss": ".item { } #nav-item { } // item", "p.latte": "<p class=\"item\" id=\"nav-item\">nav-items {include 'nav-item.latte'}",
			"s.ts": "const selected = '.item'; const name = x ? 'item' : ''; $style.title",
		])
		XCTAssertEqual(try prepare("nav-item", from: "a.scss", in: files).possible.count, 3)
	}
}
