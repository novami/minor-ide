import XCTest
@testable import MinorIDE

/// Readers of files and answers that come from elsewhere get them damaged. Whatever they return, they must
/// not stop the application. The changes are the same in every run.
final class DamagedInputTests: XCTestCase {
	private struct Generator: RandomNumberGenerator {
		var state: UInt64
		mutating func next() -> UInt64 {
			state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
			return state >> 32 | state << 32
		}
	}

	private func damage(_ samples: [String], rounds: Int = 300, _ read: ([UInt8]) -> Void) {
		var random = Generator(state: 7)
		let pieces = ["", "\n", "\t", "  ", "\"", "'", "`", "{", "}", "[", "]", "(", ")", ":", ",", "-", "$", "\\", "\0", "é", "\u{E004}", "99999999999999999999999", "-1"].map { Array($0.utf8) }
		for sample in samples {
			let source = Array(sample.utf8)
			read(source)
			for _ in 0..<rounds {
				var bytes = source
				for _ in 0..<Int.random(in: 1...3, using: &random) {
					let start = Int.random(in: 0...bytes.count, using: &random)
					let end = min(bytes.count, start + Int.random(in: 0...6, using: &random))
					bytes.replaceSubrange(start..<end, with: pieces[Int.random(in: 0..<pieces.count, using: &random)])
				}
				read(bytes)
			}
		}
	}

	func testData() {
		damage(["a: 1\nb:\n  - x: \"q\\n\"\n    y: [1, {z: 'w'}]\n  - |\n    text\nc: &a {k: *a}\n---\n? k\n: v\n"]) { _ = DataParser.parse($0, yaml: true) }
		damage([#"{"a": [1, -2.5e3, true, null, "x\u00e9\n"], /* c */ "b": {"c": {}}}"#]) { _ = DataParser.parse($0, yaml: false) }
	}

	func testMarkdown() {
		damage(["# T\n\n> - [x] a **b** `c` [l](https://e.cz \"t\")\n>   1. x\n\n|a|b|\n|-|:-:|\n|1|2\\||\n\n```php\nx\n```\n\n![i](p.png) <https://e.cz> _e_ ~~d~~\n"]) {
			_ = MarkdownHTML.body(String(decoding: $0, as: UTF8.self))
		}
	}

	func testProfilesAndCoverage() {
		damage(["version: 1\nevents: Time_(10ns) Memory_(bytes)\nfl=(1) php:internal\nfn=(1) php::strlen\n5 100 0\nfl=(2) /p/a.php\nfn=(2) run\n3 200 0\ncfl=(1)\ncfn=(1)\ncalls=1 0 0\n3 100 0\nsummary: 300 0\n"]) {
			_ = Profile.cachegrind(Data($0))
		}
		XCTAssertNotNil(Profile.cachegrind(Data("version: 1\nfn=)(\nfn=(1) a\n99999999999999999999999 1 0\n".utf8)))
		damage(["Samples:\nsamples/count cpu/nanoseconds\n 3 30000000: 1 2 2\nLocations\n 1: 0x10 M=1 a.inner /p/a.go:12:0 s=10\n 2: 0x20 M=1 a.main /p/b.go:5:0 s=3\nMappings\n"]) {
			_ = Profile.go(String(decoding: $0, as: UTF8.self))
		}
		damage(["<coverage><file name=\"/p/a.php\"><line num=\"3\" type=\"stmt\" count=\"1\"/></file></coverage>"]) {
			_ = TestCoverage.clover(Data($0), root: URL(fileURLWithPath: "/p"))
		}
	}

	func testDebugger() {
		let xml = "<response><property name=\"$a\" fullname=\"$a\" type=\"string\" size=\"3\" encoding=\"base64\"><![CDATA[YWJj]]></property></response>"
		damage(["\(xml.utf8.count)\0\(xml)\0"]) { bytes in
			var buffer = Data(bytes)
			for packet in DBGp.packets(from: &buffer) ?? [] {
				for node in DBGp.parse(packet)?.children ?? [] { _ = DBGp.literal(DBGp.property(node)) }
			}
		}
	}

	func testRedisAndTemplates() {
		damage(["HSET \"a\\x41 b\" 'c\\'d' 1\n# note\nZRANGE k 0 -1 WITHSCORES"]) { bytes in
			let text = String(decoding: bytes, as: UTF8.self), all = Array(text.utf8)
			for range in RedisCommand.ranges(in: text) {
				guard let arguments = RedisCommand.arguments(all[range]) else { continue }
				XCTAssertEqual(RedisCommand.arguments(arguments.map(RedisCommand.quoted).joined(separator: " ").utf8), arguments)
				_ = RedisReply.array(arguments.map { .bulk($0) }).table(for: arguments, limit: 2)
			}
		}
		damage(["foreach (${1:$items} as $2) {\n\t\\$1 $0\n}"]) {
			_ = CodeTemplate(name: "a", language: "*", text: String(decoding: $0, as: UTF8.self)).item(indent: "\t")
		}
	}

	func testServicesOfNette() {
		damage(["services:\n\t- App\\Foo(1, name: 2)\n\tmail: {create: App\\Mailer::make(@x, [a, b]), type: App\\M}\n\tb:\n\t\tfactory: App\\B\n\t\targuments: [1]\n\tc: @mail\n"]) {
			_ = NetteServices.definitions(in: $0)
			_ = NetteServices.name(at: $0.count / 2, in: $0, isNEON: true)
		}
	}
}
