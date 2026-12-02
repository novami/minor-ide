@testable import MinorIDE
import MinorUpdater
import XCTest

@MainActor
final class MinorIDETests: XCTestCase {
    func testMarketingVersionIsSemantic() {
        let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        XCTAssertNotNil(SemanticVersion(raw), "MARKETING_VERSION must be major.minor.patch, got '\(raw)'")
    }

    func testUpdateRepositoryIsConfigured() {
        let repository = Bundle.main.object(forInfoDictionaryKey: Updater.infoKey) as? String ?? ""
        XCTAssertEqual(repository.split(separator: "/").count, 2, "Set UPDATE_REPOSITORY in Config/App.xcconfig")
    }

    func testGitTreeGroupsFoldersAndJoinsSingleChains() {
        func change(_ path: String, _ staging: GitChange.Staging = .none) -> GitChange {
            GitChange(path: path, original: nil, kind: .modified, staging: staging, isSubmodule: false)
        }
        let tree = GitNode.tree([change("a/b/c.txt", .full), change("a/b/d.txt"), change("z.txt"), change("src/x/y.php")])
        XCTAssertEqual(tree.map(\.name), ["a/b", "src/x", "z.txt"])
        XCTAssertEqual(tree[0].children.map(\.name), ["c.txt", "d.txt"])
        XCTAssertEqual(tree[0].staging, .partial)
        XCTAssertEqual(tree[0].changes.count, 2)
    }
}
