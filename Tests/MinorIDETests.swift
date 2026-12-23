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

    func testVerificationCodesAreNotOfferedInTheEditor() {
        let key = "NSAutoFillRequiresTextContentTypeForOneTimeCodeOnMac"
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: key) as? Bool, true)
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

    func testGitTreeKeepsUntrackedFilesInAGroupAtTheBottom() {
        let changes = [GitChange(path: "a/new.txt", original: nil, kind: .untracked, staging: .none, isSubmodule: false),
                       GitChange(path: "a/old.txt", original: nil, kind: .modified, staging: .none, isSubmodule: false)]
        let tree = GitNode.grouped(changes)
        XCTAssertEqual(tree.map(\.changes.count), [1, 1])
        XCTAssertEqual(tree.last?.path, GitNode.unversioned)
        XCTAssertNotEqual(tree[0].path, tree[1].children[0].path)
    }

    func testSeveralFilesAreStagedWithoutTheConflictedOnes() {
        func change(_ path: String, _ kind: GitChange.Kind, _ staging: GitChange.Staging = .none) -> GitChange {
            GitChange(path: path, original: nil, kind: kind, staging: staging, isSubmodule: false)
        }
        let conflict = change("a", .conflicted)
        XCTAssertEqual(GitPanel.stageable([conflict, change("b", .modified), change("c", .added, .full)]).map(\.path), ["b"])
        XCTAssertEqual(GitPanel.stageable([conflict]), [conflict])
    }
}
