import XCTest
@testable import MinorIDE

final class DataCheckTests: XCTestCase {
	private func problems(_ text: String, _ path: String, schema: String? = nil) -> [String] {
		let source = Array(text.utf8)
		return DataCheck(path: path) { _ in schema.map { Data($0.utf8) } }.problems(in: source, yaml: !path.hasSuffix("json")).map { problem in
			let line = source[..<problem.range.lowerBound].count { $0 == 0x0A } + 1
			return "\(line) \(problem.kind)"
		}
	}

	func testReadsYAML() {
		let text = """
		%YAML 1.2
		---
		# comment
		base: &base
		  a: 1
		"quoted key": 'it''s'
		list:
		- one
		- two: 2
		  three: [a, {b: c, d}, "e"] # end
		-
		  - nested
		text: |
		  any: thing
		  	with a tab
		long: this goes
		  on here
		merged:
		  <<: *base
		  <<: *base
		  url: http://a.b:80/#x
		tag: !custom
		  x: y
		empty:
		? complex
		: value
		---
		second
		...
		"""
		XCTAssertEqual(problems(text, "a.yml"), [])
	}

	func testMistakesOfYAML() {
		XCTAssertEqual(problems("a: 1\nb: 2\na: 3\n", "a.yml"), ["3 duplicateKey(\"a\")"])
		XCTAssertEqual(problems("a:\n\tb: 1\n", "a.yml"), ["2 tab"])
		XCTAssertEqual(problems("a: 1\n  b: 2\n", "a.yml"), ["2 indentation"])
		XCTAssertEqual(problems("a: [1, 2\nb: 3\n", "a.yml"), ["2 unexpectedEnd"])
		XCTAssertEqual(problems("a: \"x\nb: 1\n", "a.yml"), ["1 unterminatedString"])
		XCTAssertEqual(problems("a: b: c\n", "a.yml"), ["1 unexpected(\":\")"])
	}

	func testJSON() {
		XCTAssertEqual(problems(#"{"a": [1, true, null, -1.5e3, "x\"y"], "b": {}}"#, "a.json"), [])
		XCTAssertEqual(problems("{\"a\": 1,\n}", "a.json"), ["1 unexpected(\",\")"])
		XCTAssertEqual(problems("{\"a\": 1\n\"b\": 2}", "a.json"), ["2 unexpected(\"\\\"b\")"])
		XCTAssertEqual(problems("{\"a\": nul}", "a.json"), ["1 unexpected(\"nul\")"])
		XCTAssertEqual(problems("{\"a\": 1", "a.json"), ["1 unexpectedEnd"])
		XCTAssertEqual(problems("{\"a\": 1, \"a\": 2}", "a.json"), ["1 duplicateKey(\"a\")"])
		XCTAssertEqual(problems("{ // c\n\"a\": 1,}", "tsconfig.json"), [])
	}

	func testSchemas() {
		XCTAssertEqual(problems("services:\n  web:\n    imge: x\n    ports: 80\n    environment:\n      A: 1\n    restart: ${R}\n", "docker-compose.yml"),
		               ["3 unknownKey(\"imge\", known: Optional(\"image\"))", "4 wrongType(expected: [\"array\"])"])
		XCTAssertEqual(problems("on: push\njobs:\n  a:\n    runs-on: x\n    step:\n      - run: y\n", ".github/workflows/a.yml"), ["5 unknownKey(\"step\", known: Optional(\"steps\"))"])
		let found = problems("on: [push, pul_request]\n", ".github/workflows/a.yml")
		XCTAssertTrue(found.count == 2 && found[0].hasPrefix("1 notOneOf") && found[1] == "1 missingKey(\"jobs\")", "\(found)")
		XCTAssertEqual(problems(#"{"requires": {}, "minimum-stability": "x"}"#, "composer.json").first, "1 unknownKey(\"requires\", known: Optional(\"require\"))")
		let schema = ##"{"properties": {"a": {"$ref": "#/$defs/n"}}, "$defs": {"n": {"type": "integer"}}, "required": ["b"]}"##
		XCTAssertEqual(problems("# yaml-language-server: $schema=./s.json\na: x\n", "x.yml", schema: schema), ["2 wrongType(expected: [\"integer\"])", "2 missingKey(\"b\")"])
		XCTAssertEqual(problems(#"{"$schema": "s.json", "a": 1, "b": 2}"#, "x.json", schema: schema), [])
	}

	func testTemplatesAndNumbers() {
		XCTAssertEqual(problems("a: {{ .Values.x }}\n{{- if .b }}\nc: 1\n{{- end }}\n", "t.yaml"), [])
		XCTAssertEqual(problems("[0, -1, 1.5e+3, 0.5]", "a.json"), [])
		for wrong in ["01", "1.", "-", "1e", ".5", "+1"] { XCTAssertEqual(problems("[\(wrong)]", "a.json").count, 1, wrong) }
	}

	func testHostilePatternOfASchemaEnds() {
		let schema = ##"{"patternProperties": {"^(a+)+$": {"type": "integer"}}, "additionalProperties": false}"##
		XCTAssertEqual(problems(String(repeating: "a", count: 60) + "b: 1\n# yaml-language-server: $schema=s.json\n", "x.yml", schema: schema), [])
	}

	/// Set MINORIDE_DATA_FILES to a file with paths and MINORIDE_DATA_REPORT to one for what is reported in them. Skipped otherwise.
	func testRealFiles() throws {
		let environment = ProcessInfo.processInfo.environment
		guard let list = environment["MINORIDE_DATA_FILES"], let report = environment["MINORIDE_DATA_REPORT"] else { throw XCTSkip("no files given") }
		var lines: [String] = [], count = 0
		for path in try String(contentsOfFile: list, encoding: .utf8).split(separator: "\n").map(String.init) {
			guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
			count += 1
			lines += problems(text, path).map { path + ":" + $0 }
		}
		try Data((lines + ["files \(count), problems \(lines.count)"]).joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: report))
	}
}
