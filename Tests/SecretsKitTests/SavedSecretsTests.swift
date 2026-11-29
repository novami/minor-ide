import XCTest
@testable import MinorIDE

@MainActor
final class SavedSecretsTests: XCTestCase {
	func testEveryScopeHasItsOwnAccount() {
		let global = SavedSecrets.account("database.1", in: .global)
		let one = SavedSecrets.account("database.1", in: .project(URL(fileURLWithPath: "/tmp/one")))
		let two = SavedSecrets.account("database.1", in: .project(URL(fileURLWithPath: "/tmp/two")))
		XCTAssertEqual(global, "database.1")
		XCTAssertEqual(Set([global, one, two]).count, 3)
	}
}
