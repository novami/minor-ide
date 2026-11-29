import Foundation
import XCTest
@testable import MinorIDE

final class PHPStubsTests: XCTestCase {
	private var cache = FileManager.default.temporaryDirectory

	override func setUp() {
		cache = FileManager.default.temporaryDirectory.appendingPathComponent("PHPStubsTests-\(UUID().uuidString)")
	}

	override func tearDown() {
		try? FileManager.default.removeItem(at: cache)
	}

	func testGeneratesParsableCachedStubs() throws {
		let candidates = ["/opt/homebrew/bin/php", "/usr/local/bin/php"]
		guard let php = candidates.first(where: FileManager.default.isExecutableFile) else { throw XCTSkip("PHP is not installed") }
		let environment = ProcessInfo.processInfo.environment
		let file = try XCTUnwrap(PHPStubs.file(php: php, environment: environment, cache: cache))
		let tree = PHPParser.parse([UInt8](try Data(contentsOf: file)), timeLimit: .seconds(30))
		XCTAssertEqual(tree.diagnostics.prefix(3).map { String(decoding: tree.source[max(0, Int($0.start) - 80)..<Int($0.end)], as: UTF8.self) }, [])

		let index = PHPIndex()
		index.update(file.path, source: tree.source)
		XCTAssertEqual(index.declarations(of: "strlen", in: .function).count, 1)
		XCTAssertEqual(index.declarations(of: "PHP_EOL", in: .constant).count, 1)
		let iterator = index.declarations(of: "ArrayIterator", in: .type).first?.symbol
		XCTAssertEqual(iterator?.implements.contains("SeekableIterator"), true)
		XCTAssertEqual(iterator?.members.contains { $0.name == "current" }, true)

		XCTAssertEqual(PHPStubs.file(php: php, environment: environment, cache: cache), file)
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path), [file.lastPathComponent])
	}

	func testFailingInterpreterCachesNothing() throws {
		XCTAssertNil(PHPStubs.file(php: "/usr/bin/false", environment: [:], cache: cache))
		// Succeeds, but prints no stubs.
		XCTAssertNil(PHPStubs.file(php: "/usr/bin/true", environment: [:], cache: cache))
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path), [])
	}
}
