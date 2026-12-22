import XCTest
@testable import MinorIDE

final class LanguageChoicesTests: XCTestCase {
	func testExtensionAndSingleFile() throws {
		let name = "LanguageChoicesTests"
		let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
		defer { defaults.removePersistentDomain(forName: name) }

		LanguageChoices.choose(.php, path: "/a/x.l", wholeExtension: true, defaults: defaults)
		XCTAssertEqual(LanguageChoices.choice(forPath: "/b/y.L", defaults: defaults)?.language?.name, "PHP")
		LanguageChoices.choose(nil, path: "/a/x.l", wholeExtension: false, defaults: defaults)
		XCTAssertNotNil(LanguageChoices.choice(forPath: "/a/x.l", defaults: defaults))
		XCTAssertNil(LanguageChoices.choice(forPath: "/a/x.l", defaults: defaults)?.language)
		LanguageChoices.forget(path: "/a/x.l", defaults: defaults)
		XCTAssertNil(LanguageChoices.choice(forPath: "/a/x.l", defaults: defaults))
	}
}
