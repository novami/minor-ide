import Foundation
import MinorUpdater
import XCTest
@testable import MinorIDE

final class PluralRuleTests: XCTestCase {
	let czech = try! PluralRules(["one": "i = 1 and v = 0", "few": "i = 2..4 and v = 0", "many": "v != 0"])

	func testCzechCategories() throws {
		XCTAssertEqual(czech.category(PluralOperands(1)), .one)
		XCTAssertEqual(czech.category(PluralOperands(3)), .few)
		XCTAssertEqual(czech.category(PluralOperands(5)), .other)
		XCTAssertEqual(czech.category(PluralOperands(0)), .other)
		XCTAssertEqual(czech.category(PluralOperands(1.5)), .many)
		XCTAssertEqual(czech.category(try XCTUnwrap(PluralOperands(decimal: "1.0"))), .many)
	}

	func testModuloListsAndSamples() throws {
		// Russian "few", with a sample list that must be ignored.
		let rule = try PluralRule("v = 0 and i % 10 = 2..4 and i % 100 != 12..14 @integer 2~4, 22~24")
		XCTAssertTrue(rule.matches(PluralOperands(22)))
		XCTAssertFalse(rule.matches(PluralOperands(12)))
		try XCTAssertTrue(PluralRule("n = 0,1 or n = 11..99").matches(PluralOperands(42)))
		XCTAssertThrowsError(try PluralRule("i = = 1"))
		XCTAssertThrowsError(try PluralRule("x = 1"))
	}
}

final class LabelAndCaseTests: XCTestCase {
	func testLabelSuffixAndTitleCase() throws {
		func localizer(_ meta: String) throws -> Localizer {
			Localizer(chain: [try Catalog(data: Data(#"{ "$meta": { "locale": "xx", \#(meta) }, "a": "b" }"#.utf8))])
		}
		let previous = L10n.current
		defer { L10n.current = previous }
		L10n.current = try localizer(#""menuCase": "title""#)
		XCTAssertEqual("Name".label, "Name:")
		XCTAssertEqual("pin enclosing lines in the file".titleCased, "Pin Enclosing Lines in the File")
		L10n.current = try localizer(#""labelSuffix": "\u00a0:""#)
		XCTAssertEqual("Nom".label, "Nom\u{a0}:")
		XCTAssertEqual("wrap lines".titleCased, "wrap lines")
	}
}

final class LocalizerTests: XCTestCase {
	static let czechFile = #"""
	{
		"$meta": { "locale": "cs-CZ", "name": "Čeština", "englishName": "Czech", "fallback": "en-US",
			"plural": { "one": "i = 1 and v = 0", "few": "i = 2..4 and v = 0", "many": "v != 0" } },
		"project": { "delete": { "confirmation": { "text": "Smazat projekt „{projectName}“?" } } },
		"files": { "selected": { "one": "Vybrán {count} soubor", "few": "Vybrány {count} soubory", "many": "Vybráno {count} souboru", "other": "Vybráno {count} souborů" } },
		"docker": { "container": { "text": "kontejner", "variants": { "genitive": "kontejneru" } } },
		"size": "Velikost {size, bytes}, {{doslova}}"
	}
	"""#

	static let englishFile = #"""
	{
		"$meta": { "locale": "en-US", "plural": { "one": "i = 1 and v = 0" }, "keepEnglish": ["git"] },
		"files": { "selected": { "one": "{count} file selected", "other": "{count} files selected" } },
		"only": { "english": "Only in English" },
		"git": { "commit": "Commit" }
	}
	"""#

	func localizer() throws -> Localizer {
		Localizer(chain: [try Catalog(data: Data(Self.czechFile.utf8)), try Catalog(data: Data(Self.englishFile.utf8))])
	}

	func testTextsPluralsVariantsAndFormats() throws {
		let l = try localizer()
		XCTAssertEqual(l.string("project.delete.confirmation", ["projectName": .text("Web")]), "Smazat projekt „Web“?")
		XCTAssertEqual(l.string("files.selected", count: 1), "Vybrán 1 soubor")
		XCTAssertEqual(l.string("files.selected", count: 3), "Vybrány 3 soubory")
		XCTAssertEqual(l.string("files.selected", count: 12), "Vybráno 12 souborů")
		XCTAssertEqual(l.string("docker.container", variant: "genitive"), "kontejneru")
		XCTAssertEqual(l.string("docker.container"), "kontejner")
		XCTAssertTrue(l.string("size", ["size": .integer(2_000_000)]).hasSuffix("MB, {doslova}"))
	}

	func testMissingTranslationIsMarkedInDebug() throws {
		try XCTAssertEqual(localizer().string("only.english"), "⟦only.english⟧")
		try XCTAssertEqual(localizer().string("no.such.key"), "⟦no.such.key⟧")
	}

	func testKeptEnglishFallsBackWithoutMarker() throws {
		try XCTAssertEqual(localizer().string("git.commit"), "Commit")
	}

	func testCatalogReportsProblemsAndParserReportsDuplicates() throws {
		let source = #"{ "$meta": { "locale": "de-DE" }, "a": { "b": "x {broken" }, "c": "1", "c": "2" }"#
		let parsed = try JSONTreeParser.parse(Data(source.utf8))
		XCTAssertEqual(parsed.duplicates.map(\.path), ["c"])
		let catalog = try Catalog(tree: parsed.tree)
		XCTAssertEqual(catalog.problems.count, 1)
		XCTAssertEqual(catalog.messages["a.b"]?.text?.segments, [.literal("x {broken")])
	}

	func testLanguageResolution() {
		let available = ["cs-CZ", "en-US", "pt-BR"]
		XCTAssertEqual(L10n.resolve(preference: nil, available: available, preferred: ["cs", "en"]), "cs-CZ")
		XCTAssertEqual(L10n.resolve(preference: "system", available: available, preferred: ["de-DE", "pt-PT"]), "pt-BR")
		XCTAssertEqual(L10n.resolve(preference: "en-US", available: available, preferred: ["cs-CZ"]), "en-US")
		XCTAssertEqual(L10n.resolve(preference: nil, available: available, preferred: ["ja"]), "en-US")
	}
}

#if DEBUG // the tooling is not part of Release builds, which benchmarks test
final class ToolingTests: XCTestCase {
	/// The real language files: Czech complete, no unused or missing keys (CI gate, was `make l10n-check`).
	func testShippedLanguageFilesAreValid() {
		let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
		let report = Validator(directory: root.appendingPathComponent("Resources/Localization"),
		                       sources: root, required: ["cs-CZ"]).run()
		XCTAssertTrue(report.errors.isEmpty, report.errors.joined(separator: "\n"))
	}

	/// Sentences flow and wrap by the width of the window. A line of its own is for a list, a command or a new paragraph.
	func testSentencesAreNotBrokenByHand() throws {
		func check(_ value: Any, _ key: String) {
			if let group = value as? [String: Any] { return group.forEach { check($1, key + "." + $0) } }
			guard let text = value as? String, !key.hasSuffix(".updates.notes") else { return } // a list
			XCTAssertNil(text.range(of: "[.。!?！？]\n[^\n{]", options: .regularExpression), key)
		}
		let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
		let folder = root.appendingPathComponent("Resources/Localization")
		let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
		XCTAssertGreaterThan(files.count, 1)
		for file in files { check(try JSONSerialization.jsonObject(with: Data(contentsOf: file)), file.lastPathComponent) }
	}

	/// The Help book: sources valid in every language and the generated files up to date (CI gate).
	func testShippedHelpIsValidAndUpToDate() throws {
		let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
		var report = Validator.Report()
		let (_, english) = try XCTUnwrap(Validator.read(root.appendingPathComponent("Resources/Localization/en-US.json"), into: &report))
		let output = HelpGenerator(sources: root.appendingPathComponent("Tools/Help"), required: ["cs-CZ", "de-DE", "es-419", "fr-FR", "ja-JP", "pl-PL"],
		                           keptLabels: HelpGenerator.keptLabels(of: english)).run()
		XCTAssertTrue(output.report.errors.isEmpty, output.report.errors.joined(separator: "\n"))
		let book = root.appendingPathComponent("Resources/MinorIDE.help/Contents/Resources")
		for (path, text) in output.files {
			XCTAssertEqual(try? String(contentsOf: book.appendingPathComponent(path), encoding: .utf8), text, "\(path) is out of date, run Tools/l10n.sh generate")
		}
	}

	func testHelpGeneratorFindsProblems() throws {
		let page = "<html lang=\"{{lang}}\">\n<p>{{a.one}}</p>\n<p>{{a.two}}</p>\n"
		func texts(_ locale: String, _ body: String) -> String {
			let meta = "\"$meta\": { \"locale\": \"" + locale + "\", \"name\": \"N\", \"englishName\": \"N\", \"plural\": { \"one\": \"i = 1 and v = 0\" } }"
			return "{ " + meta + ", " + body + " }"
		}
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("HelpTests-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: dir.appendingPathComponent("Pages"), withIntermediateDirectories: true)
		try FileManager.default.createDirectory(at: dir.appendingPathComponent("Texts"), withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }
		try page.write(to: dir.appendingPathComponent("Pages/p.html"), atomically: true, encoding: .utf8)
		try texts("en-US", #""a": { "one": "Use <b>Run › Debug File</b>", "two": "Two", "three": "Unused" }"#)
			.write(to: dir.appendingPathComponent("Texts/en-US.json"), atomically: true, encoding: .utf8)
		try texts("cs-CZ", #""a": { "one": "Použij <b>Spustit › Ladit soubor</b>" }"#)
			.write(to: dir.appendingPathComponent("Texts/cs-CZ.json"), atomically: true, encoding: .utf8)
		let output = HelpGenerator(sources: dir, required: ["cs-CZ"], keptLabels: ["Debug File"]).run()
		for text in ["\"Debug File\" stays English", "a.two is not translated", "a.three is not used in any page"] {
			XCTAssertTrue(output.report.errors.contains { $0.contains(text) }, text)
		}
		XCTAssertEqual(output.files["cs.lproj/p.html"]?.contains("<html lang=\"cs\">"), true)
		XCTAssertEqual(output.files["cs.lproj/p.html"]?.contains("<p>Two</p>"), true) // falls back to English
	}

	func write(_ files: [String: String]) throws -> URL {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("L10nTests-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: dir.appendingPathComponent("Sources"), withIntermediateDirectories: true)
		for (name, text) in files { try text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8) }
		return dir
	}

	static let english = #"""
	{
		"$meta": { "locale": "en-US", "name": "English", "englishName": "English", "plural": { "one": "i = 1 and v = 0" } },
		"files": {
			"selected": { "note": "Status bar.", "one": "{count} file selected", "other": "{count} files selected" },
			"open": "Open {path} at {date, date:short}"
		},
		"docker": { "container": { "text": "container", "variants": { "genitive": "container" } } },
		"default": "Default"
	}
	"""#

	func testGeneratesTypedAccessors() throws {
		let code = Generator.swift(source: Self.english, catalog: try Catalog(data: Data(Self.english.utf8)))
		XCTAssertTrue(code.contains("/// Status bar.\n\t\tpublic static func selected(count: Int) -> String { L10n.string(\"files.selected\", count: count) }"))
		XCTAssertTrue(code.contains("public static func `open`(path: some CustomStringConvertible, date: Date) -> String"))
		XCTAssertTrue(code.contains("public enum ContainerVariant: String, Sendable { case genitive }"))
		XCTAssertTrue(code.contains("public static var `default`: String { L10n.string(\"default\") }"))
	}

	func testValidatorKeepsEnglishKeys() throws {
		let english = #"""
		{
			"$meta": { "locale": "en-US", "name": "English", "englishName": "English", "plural": { "one": "i = 1 and v = 0" }, "keepEnglish": ["git", "nothing"] },
			"git": { "commit": "Commit", "push": "Push" },
			"save": "Save"
		}
		"""#
		let czech = #"""
		{
			"$meta": { "locale": "cs-CZ", "name": "Čeština", "englishName": "Czech", "plural": { "one": "i = 1 and v = 0", "few": "i = 2..4 and v = 0", "many": "v != 0" } },
			"git": { "push": "Odeslat" },
			"save": "Uložit"
		}
		"""#
		let dir = try write(["en-US.json": english, "cs-CZ.json": czech, "Sources/a.swift": "_ = Strings.git.commit + Strings.git.push + Strings.save"])
		defer { try? FileManager.default.removeItem(at: dir) }
		let report = Validator(directory: dir, sources: dir.appendingPathComponent("Sources"), required: ["cs-CZ"]).run()
		XCTAssertEqual(report.errors.count, 2, report.errors.joined(separator: "\n"))
		XCTAssertTrue(report.errors.contains { $0.contains("git.push stays in English") })
		XCTAssertTrue(report.errors.contains { $0.contains("keepEnglish entry nothing matches no message") })
		XCTAssertEqual(report.completeness.first?.total, 1)
	}

	func testValidatorFindsProblems() throws {
		let czech = #"""
		{
			"$meta": { "locale": "cs-CZ", "name": "Čeština", "englishName": "Czech",
				"plural": { "one": "i = 1 and v = 0", "few": "i = 2..4 and v = 0", "many": "v != 0" } },
			"files": {
				"selected": { "one": "Vybrán {count} soubor", "two": "x", "other": "Vybráno {count} souborů" },
				"open": "Otevřít {path} {date}",
				"extra": "Navíc"
			},
			"docker": { "container": "kontejner" }
		}
		"""#
		let dir = try write(["en-US.json": Self.english, "cs-CZ.json": czech, "Sources/a.swift": "_ = Strings.files.selected(count: 1) + Strings.files.open"])
		defer { try? FileManager.default.removeItem(at: dir) }
		let report = Validator(directory: dir, sources: dir.appendingPathComponent("Sources"), required: ["cs-CZ"]).run()
		let expected = [
			"\"two\" never applies", "\"few\" is missing", "\"many\" is missing", "{date} must have the format \"date:short\"",
			"files.extra is not in en-US.json", "variant \"genitive\" is missing", "default is not translated", "docker.container is not used",
		]
		for text in expected { XCTAssertTrue(report.errors.contains { $0.contains(text) }, "\(text)") }
		XCTAssertEqual(report.completeness.first?.done, 0)
	}
}
#endif

final class UpdateErrorTextTests: XCTestCase {
	func testReasonsOfFailedUpdatesAreTranslated() {
		func text(_ error: UpdateError) -> String { AppUpdates.errorText(error.localizedDescription) }
		XCTAssertEqual(text(.http(503)), Strings.updates.errorServer(status: "503"))
		XCTAssertEqual(text(.adminFailed("no: disk")), Strings.updates.errorAdmin(reason: "no: disk"))
		XCTAssertEqual(text(.quarantineNotRemoved("/A b.app")), Strings.updates.errorQuarantine(path: "/A b.app"))
		XCTAssertEqual(text(.signatureInvalid(-67062)), Strings.updates.errorUnverified)
		XCTAssertEqual(text(.digestMismatch), Strings.updates.errorUnverified)
		XCTAssertEqual(text(.assetMissing("a.zip")), Strings.updates.errorRelease)
		XCTAssertEqual(AppUpdates.errorText("other"), "other")
	}
}
