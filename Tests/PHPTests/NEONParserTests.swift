import XCTest
@testable import MinorIDE

final class NEONParserTests: XCTestCase {
	/// The first error as `code text`, nil for a valid document.
	private func error(_ source: String) -> String? {
		let bytes = Array(source.utf8)
		return NEONParser.firstError(in: bytes).map { "\($0.code) \(String(decoding: bytes[$0.range], as: UTF8.self))" }
	}

	func testValidDocuments() {
		let documents = [
			"", "# only a comment\n", "scalar", "- a\n- - b\n  - c\n-\n", "a:\nb: 1\n",
			"""
			parameters:
				dsn: 'mysql:host=%host%;dbname=x' # comment
				quoted: "a\\t\\u00e1 \\"b\\""
				text: \'\'\'
					multi 'line'
				\'\'\'
				url: http://example.com:80/#anchor
				negative: -5

			services:
				- App\\Model\\Users(@database, wwwDir: %wwwDir%)
				-
					factory: App\\Mailer
					setup:
						- setFrom('a@b.cz')
						- '@self::init'(1, [a, b], {c: d, e = f,})
				- factory: App\\Router
				  autowired: false
				router: App\\Router::create()::done
				list:
				- one
				- two
				multiline: [
					a,
					b: c
				]
			""",
			"a:\r\n  b: 1\r\n\r\n  c: 2\r\n",
			"null: 1\ntrue: 2\nyes: 3", "- a: 1\n\tb: 2\n- c: 3\n  d: 4",
		]
		for source in documents { XCTAssertNil(error(source), source) }
	}

	func testErrors() {
		XCTAssertEqual(error("a: 'x\nb: 1"), "unterminatedString 'x")
		XCTAssertEqual(error("a: '''\nx"), "unterminatedString '''")
		XCTAssertEqual(error("a: \"\\q\""), "invalidEscape \\q")
		XCTAssertEqual(error("a: 1\n  b: 2"), "badIndentation b")
		XCTAssertEqual(error("a:\n    b: 1\n  c: 2"), "badIndentation c")
		XCTAssertEqual(error("a:\n\tb: 1\n  c: 2"), "mixedIndentation c")
		XCTAssertEqual(error("a: 1\na: 2"), #"duplicateKey("a") a"#)
		XCTAssertEqual(error("a: {b: 1, 'b': 2}"), #"duplicateKey("b") 'b'"#)
		XCTAssertEqual(error("[a]: 1"), "unacceptableKey [")
		XCTAssertEqual(error("a: [1, 2"), "unexpected ")
		XCTAssertEqual(error("a: [1)"), "unexpected )")
		XCTAssertEqual(error("a: b: c"), "unexpected :")
		XCTAssertEqual(error("a: 1\nb"), "unexpected ")
		XCTAssertEqual(error("a: 'b' c"), "unexpected c")
		XCTAssertEqual(error("a: `b`"), "unexpected `")
		XCTAssertEqual(error(String(repeating: "[", count: 300)), "tooDeep [")
	}
}
