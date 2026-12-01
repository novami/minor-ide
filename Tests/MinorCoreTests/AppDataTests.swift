import XCTest
@testable import MinorIDE

final class AppDataTests: XCTestCase {
	func testTestsStayOutOfTheUserData() {
		let home = FileManager.default.homeDirectoryForCurrentUser.path
		for url in [Session.defaultURL, BackupStore.defaultRoot, LocalHistory.defaultRoot, SettingsFile.userURL,
		            ProjectTrust.defaultURL] {
			XCTAssertFalse(url.path.hasPrefix(home + "/"), url.path)
		}
	}
}
