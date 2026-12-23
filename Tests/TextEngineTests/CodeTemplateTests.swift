import XCTest
@testable import MinorIDE

final class CodeTemplateTests: XCTestCase {
	private func text(_ source: String, indent: String = "\t") -> Snippet {
		CodeTemplate(name: "x", language: "*", text: source).item(indent: indent)?.snippet ?? Snippet(text: "")
	}

	func testOnlyNumbersAreStops() {
		let s = text("foreach ($${1:items} as $$2) {\n\t$0\n}")
		XCTAssertEqual(s.text, "foreach ($items as $) {\n\t\n}")
		XCTAssertEqual(s.stops.count, 3)
		for code in [#"$x = new \App\Model\$name; $$x; "\\n{$x}" ${x} ${1 $"#, "}", #"\"#] { XCTAssertEqual(text(code).text, code) }
		XCTAssertEqual(text(#"preg_replace($a, '\$1', $b)"#).text, "preg_replace($a, '$1', $b)")
		XCTAssertEqual(text(#"${1:\App\$x}!"#).text, #"\App\$x!"#)
	}

	func testCodeFromTheEditorComesBackTheSame() {
		let code = #"preg_replace('~a~', '$1 ${2}', $x) . "\$3 \\n""#
		XCTAssertEqual(text(CodeTemplate.escaping(#"'$1 ${2}' $x \n"#)).text, #"'$1 ${2}' $x \n"#)
		XCTAssertEqual(text(CodeTemplate.escaping(code)).stops.count, 1)
	}

	func testTabsBecomeTheIndentationOfTheFile() {
		XCTAssertEqual(text("a\n\t\tb\tc", indent: "  ").text, "a\n    b\tc")
	}

	func testSettingsKeepOnlyCompleteTemplates() throws {
		let template = CodeTemplate(name: "fore", language: "php", detail: "loop", text: "foreach")
		let data = try SettingsFile.updating(Data(#"{"wrap_lines": true}"#.utf8), section: nil, key: "templates",
		                                     value: .array([template.json, ["name": "a b", "text": "x"], ["name": "n"], 5]))
		let file = try SettingsFile(json: data)
		XCTAssertEqual(file.templates, [template])
		XCTAssertEqual(file.wrapLines, true)
		XCTAssertTrue(template.applies(to: "php") && !template.applies(to: "go"))
		XCTAssertFalse(CodeTemplate.isName("1a") || CodeTemplate.isName("") || CodeTemplate.isName("a-b"))
	}

	func testAnExactNameWinsAndAKeywordNoLongerHidesTheList() throws {
		var list = CompletionList(["items": [["label": "iframe"], ["label": "if"]]])
		list.silentWords = ["if", "else"]
		list.add(templates: [try XCTUnwrap(CodeTemplate(name: "if", language: "*", text: "if ($1) {}").item(indent: "\t"))])
		XCTAssertEqual(list.silentWords, ["else"])
		let shown = list.filtered(by: "if")
		XCTAssertTrue(list.items[shown[try XCTUnwrap(list.template(named: "if", in: shown))]].isTemplate)
		XCTAssertNil(list.template(named: "i", in: shown))
	}

	@MainActor
	func testSelectedCodeLosesSharedIndentation() {
		XCTAssertEqual(CodeTemplates.unindented("if (a) {\n\t\t\tb();\n\n\t\t}"), "if (a) {\n\tb();\n\n}")
		XCTAssertEqual(CodeTemplates.unindented("\t\ta\n\t\tb"), "a\nb")
		XCTAssertEqual(CodeTemplates.unindented("one"), "one")
	}

	@MainActor
	func testSheetSavesWhatIsCompleteAndKeepsABrokenFile() throws {
		let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
		defer { try? FileManager.default.removeItem(at: url) }
		let one = CodeTemplate(name: "one", language: "php", text: "1")
		try SettingsFile.updating(nil, section: nil, key: "templates", value: .array([one.json])).write(to: url)
		let sheet = TemplatesSheet(store: SettingsStore(url: url), language: "php", code: "echo $1;")
		XCTAssertEqual(sheet.drafts.last, CodeTemplate(name: "", language: "php", text: #"echo \$1;"#))
		sheet.savePressed(nil)
		XCTAssertEqual(SettingsFile.load(url)?.templates, [one], "one without a name was saved")

		try Data("{ broken".utf8).write(to: url)
		TemplatesSheet(store: SettingsStore(url: url), language: "php", code: "").savePressed(nil)
		XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "{ broken")
	}
}
