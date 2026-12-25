import Foundation
import XCTest
@testable import MinorIDE

/// Golden tests: each Golden/<name>.<ext> is lexed line by line and compared with
/// Golden/<name>.<ext>.tokens ("line:column kind text" per token). MINORIDE_UPDATE_GOLDEN=1
/// rewrites the expected files. Review the diff before committing.
final class GoldenTests: XCTestCase {
	static let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Golden")

	static var cases: [String] {
		((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
			.filter { !$0.hasSuffix(".tokens") && $0 != ".DS_Store" }.sorted()
	}

	static func render(_ text: String, lexer: any Lexer) -> String {
		let rope = Rope(text)
		var state = LexState.start
		var out = ""
		for line in 0..<rope.lineCount {
			let bytes = rope.bytes(in: rope.lineRange(line))
			var tokens: [Token] = []
			lexer.lex(bytes[...], state: &state, tokens: &tokens)
			for t in tokens {
				let text = String(decoding: bytes[t.start..<t.end], as: UTF8.self)
				out += "\(line + 1):\(t.start + 1) \(t.kind.name) \(text)\n"
			}
		}
		return out
	}

	func testGolden() throws {
		XCTAssertGreaterThan(Self.cases.count, 10)
		for name in Self.cases { try check(name) }
	}

	private func check(_ name: String) throws {
		let source = Self.dir.appendingPathComponent(name)
		let lexer = try XCTUnwrap(Languages.lexer(forPath: name), "no lexer for \(name)")
		let actual = Self.render(try String(contentsOf: source, encoding: .utf8), lexer: lexer)
		let expectedURL = source.appendingPathExtension("tokens")
		if ProcessInfo.processInfo.environment["MINORIDE_UPDATE_GOLDEN"] == "1" {
			try actual.write(to: expectedURL, atomically: true, encoding: .utf8)
			return
		}
		let expected = try String(contentsOf: expectedURL, encoding: .utf8)
		XCTAssertEqual(actual, expected, name)
	}
}
