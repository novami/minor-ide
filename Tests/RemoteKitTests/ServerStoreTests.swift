import Foundation
import XCTest
@testable import MinorIDE

final class ServerStoreTests: XCTestCase {
	func testSavesEditsAndRemovesWithoutPasswords() throws {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("srv-" + UUID().uuidString)
		defer { try? FileManager.default.removeItem(at: dir) }
		let store = ServerStore(storeURL: dir.appendingPathComponent("servers.json"))
		var web = RemoteServer(name: "web", host: "example.com", user: "deploy", remotePath: "/var/www",
		                       production: true)
		let ftp = RemoteServer(name: "Hosting", kind: .sftp, host: "sftp.example.com", user: "u", authentication: .password)
		try store.save(web)
		try store.save(ftp)
		XCTAssertEqual(store.load().map(\.name), ["Hosting", "web"])

		web.port = 2222
		try store.save(web)
		XCTAssertEqual(store.load().last, web)
		XCTAssertEqual(web.summary, "deploy@example.com:2222/var/www")

		let json = try String(contentsOf: store.storeURL, encoding: .utf8)
		XCTAssertTrue(json.contains("\"servers\""))
		XCTAssertFalse(json.contains("\"password\" :"))

		try store.remove(id: web.id)
		XCTAssertEqual(store.load(), [ftp])
	}

	func testItemOfARemovedKindIsSkippedAndTheOthersStay() throws {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("srv-" + UUID().uuidString)
		defer { try? FileManager.default.removeItem(at: dir) }
		let store = ServerStore(storeURL: dir.appendingPathComponent("servers.json"))
		let kept = RemoteServer(name: "kept", host: "h")
		try store.save(kept)
		var json = try String(contentsOf: store.storeURL, encoding: .utf8)
		json = json.replacingOccurrences(of: "\"servers\" : [", with: "\"servers\" : [{\"id\":\"\(UUID().uuidString)\",\"name\":\"old\",\"kind\":\"ftps\",\"host\":\"h\"},")
		try json.write(to: store.storeURL, atomically: true, encoding: .utf8)
		XCTAssertEqual(store.load(), [kept])
	}

	func testSftpUsesTheLoginOfItsSSHServer() throws {
		let ssh = RemoteServer(name: "box", kind: .ssh, host: "box.example.com", user: "me", keepAlive: 10)
		let sftp = RemoteServer(name: "files", kind: .sftp, remotePath: "/srv", sshID: ssh.id)
		XCTAssertTrue(sftp.isComplete)
		XCTAssertEqual(sftp.endpoint(among: [ssh, sftp]), ssh)
		XCTAssertNil(sftp.endpoint(among: [sftp]))
		XCTAssertEqual(sftp.summary(linked: ssh), "box/srv")
		XCTAssertEqual(ssh.effectiveKeepAlive, 10)
		XCTAssertEqual(RemoteServer(name: "x", host: "h").effectiveKeepAlive, RemoteServer.defaultKeepAlive)
		XCTAssertFalse(RemoteServer(name: "x", kind: .ssh, host: "h", keepAlive: 4000).isComplete)
		// A file saved before the new fields existed still loads.
		let old = Data(#"{"id":"\#(UUID().uuidString)","name":"o","kind":"sftp","host":"h","user":"","authentication":"key","keyFile":"","remotePath":"","production":false}"#.utf8)
		let loaded = try JSONDecoder().decode(RemoteServer.self, from: old)
		XCTAssertNil(loaded.sshID)
		XCTAssertNil(loaded.keepAlive)
	}

	func testCompletenessAndPasswordDependOnKind() {
		var s = RemoteServer(name: "x", host: "h")
		XCTAssertTrue(s.isComplete)
		XCTAssertFalse(s.usesPassword)
		s.port = 0
		XCTAssertFalse(s.isComplete)
		s.port = nil
		s.authentication = .password
		XCTAssertTrue(s.usesPassword)
	}

	func testProjectServersShareLocalSettingsAndStayOutOfGit() throws {
		let project = FileManager.default.temporaryDirectory.appendingPathComponent("prj-" + UUID().uuidString)
		defer { try? FileManager.default.removeItem(at: project) }
		let local = ServerStore.projectURL(project)
		try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
		try #"{"paths": {"php": "/opt/php"}, "databases": [5]}"#.write(to: local, atomically: true, encoding: .utf8)

		let store = ServerStore(project: project)
		let web = RemoteServer(name: "web", host: "example.com", port: 2222)
		try store.save(web)
		XCTAssertEqual(store.load(), [web])
		let json = try JSONSerialization.jsonObject(with: Data(contentsOf: local)) as? [String: Any]
		XCTAssertEqual((json?["paths"] as? [String: String]), ["php": "/opt/php"])
		XCTAssertEqual((json?["databases"] as? [Int]), [5])

		let ignore = project.appendingPathComponent(".minoride/.gitignore")
		try XCTAssertEqual(String(contentsOf: ignore, encoding: .utf8), "local.json\n")
		try store.save(web)
		try XCTAssertEqual(String(contentsOf: ignore, encoding: .utf8), "local.json\n")

		let latin = Data([0x23, 0xE9, 0x0A]) // not UTF-8, so not ours to rewrite
		try latin.write(to: ignore)
		try store.save(web)
		try XCTAssertEqual(Data(contentsOf: ignore), latin)

		try "{ broken".write(to: local, atomically: true, encoding: .utf8)
		XCTAssertTrue(store.load().isEmpty)
		XCTAssertThrowsError(try store.save(web))
		try XCTAssertEqual(String(contentsOf: local, encoding: .utf8), "{ broken")
	}
}
