import XCTest
@testable import MinorIDE

final class NEONNamesTests: XCTestCase {
	private let library = """
	<?php namespace App;
	class Base { const LEVEL = 1; static function create() {} }
	class Router extends Base { function setUp() {} }
	"""

	private let neon = """
	parameters:
		level: App\\Router::LEVEL
		pattern: App\\Missing
	services:
		- App\\Router
		router: \\App\\Router::create(@App\\Router)
		other:
			factory: 'App\\Router'
			setup:
				- setUp()
		-
			type: App\\Gone
			arguments: [App\\Base::LEVEL, 'App\\Quoted', "text App\\\\No", App]
	"""

	private func index(_ files: [String: [UInt8]]) -> PHPIndex {
		let index = PHPIndex()
		for (path, source) in files where !PHPReading.isNEON(path) { index.update(path, source: source) }
		return index
	}

	private func offset(of needle: String, in text: String) throws -> Int {
		let range = try XCTUnwrap(text.range(of: needle))
		return text[..<range.lowerBound].utf8.count
	}

	private func texts(_ ranges: [Range<Int32>], in source: [UInt8]) -> [String] {
		ranges.map { String(decoding: source[Int($0.lowerBound)..<Int($0.upperBound)], as: UTF8.self) }
	}

	func testReferences() {
		let names = NEONNames(source: Array(neon.utf8))
		XCTAssertEqual(names.references.map { $0.type + ($0.member.map { "::" + $0 } ?? "") }, [
			"App\\Router::LEVEL", "App\\Missing", "App\\Router", "App\\Router::create", "App\\Router", "App\\Router",
			"App\\Gone", "App\\Base::LEVEL", "App\\Quoted",
		])
		XCTAssertEqual(names.calls(of: "setup").count, 1)
		// A service name, not a class.
		XCTAssertEqual(NEONNames(source: Array("a: @router::create".utf8)).references, [])
	}

	func testDefinitions() throws {
		let files = ["lib.php": Array(library.utf8)]
		let source = Array(neon.utf8)
		func definition(at needle: String, plus: Int) throws -> [String] {
			let reading = PHPReading("a.neon", source, index: PHPIndex())
			let offset = try offset(of: needle, in: neon) + plus
			return reading.offsets(of: offset).lazy.map {
				PHPDefinition.find(at: $0, source: reading.source, path: "a.neon", index: self.index(files)) { files[$0] }
			}.first { !$0.isEmpty }?.map(\.symbol.name) ?? []
		}
		XCTAssertEqual(try definition(at: "App\\Router::create", plus: 2), ["App\\Router"])
		XCTAssertEqual(try definition(at: "create(", plus: 1), ["create"])
		XCTAssertEqual(try definition(at: "LEVEL", plus: 1), ["LEVEL"])
		XCTAssertEqual(try definition(at: "setUp", plus: 1), [])
	}

	func testUsagesAndRename() throws {
		let files = ["lib.php": Array(library.utf8), "a.neon": Array(neon.utf8)]
		let index = index(files)
		let at = try offset(of: "class Router", in: library) + 6
		let usages = PHPUsages.find(at: at, source: Array(library.utf8), path: "lib.php", index: index,
		                            files: Array(files.keys)) { files[$0] }
		XCTAssertEqual(usages.filter { $0.path == "a.neon" }.count, 5)

		// Started in the NEON file. The declaration and both kinds of files change.
		let rename = try PHPRename.prepare(at: try offset(of: "- App\\Router", in: neon) + 7, source: Array(neon.utf8),
		                                   path: "a.neon", index: index, files: Array(files.keys)) { files[$0] }
		let plan = try rename.plan(to: "Routes")
		XCTAssertEqual(texts(plan.edits["a.neon"] ?? [], in: Array(neon.utf8)), Array(repeating: "Router", count: 5))
		XCTAssertEqual(texts(plan.edits["lib.php"] ?? [], in: Array(library.utf8)), ["Router"])

		let method = try PHPRename.prepare(at: try offset(of: "setUp", in: library), source: Array(library.utf8),
		                                   path: "lib.php", index: index, files: Array(files.keys)) { files[$0] }
		XCTAssertNil(method.places["a.neon"])
		XCTAssertEqual(method.uncertain, 1)
	}

	func testUnknownClasses() {
		let problems = NEONInspection.problems(in: Array((neon + "\nnamespace: [App\\Router, Nowhere\\Thing::run]").utf8),
		                                       index: index(["lib.php": Array(library.utf8)]))
		XCTAssertEqual(problems.map(\.name), ["App\\Gone", "Nowhere\\Thing"])
		XCTAssertEqual(NEONInspection.problems(in: Array("a: App".utf8), index: PHPIndex()), [])
		XCTAssertEqual(NEONInspection.problems(in: Array("a: Lib\\Sub".utf8),
		                                       index: index(["x.php": Array("<?php namespace Lib\\Sub; class A {}".utf8)])), [])
	}
}
