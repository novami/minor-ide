import Foundation
import XCTest
@testable import MinorIDE

final class LoginEnvironmentTests: XCTestCase {
	func testReadsChosenVariablesFromTheShellBetweenMarkers() throws {
		// An empty ZDOTDIR keeps the user's own startup files out; .zshrc printing is simulated.
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LoginEnvironmentTests-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }
		try Data("echo welcome\nexport PATH=/custom/bin:$PATH\nexport GOFLAGS=-mod=mod\nexport SECRET=x\n".utf8).write(to: dir.appendingPathComponent(".zshrc"))
		let env = LoginEnvironment.load(shell: "/bin/zsh", environment: ["ZDOTDIR": dir.path, "HOME": dir.path, "PATH": "/usr/bin:/bin"])
		XCTAssertTrue(env.fromShell)
		XCTAssertEqual(env.values["PATH"]?.hasPrefix("/custom/bin:"), true)
		XCTAssertEqual(env.values["GOFLAGS"], "-mod=mod")
		XCTAssertNil(env.values["SECRET"])
		XCTAssertEqual(env.which("ls"), "/bin/ls")
	}

	func testSkipsAGitThatDoesNotStart() throws {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LoginEnvironmentTests-\(UUID().uuidString)")
		defer { try? FileManager.default.removeItem(at: dir) }
		// The header of a program for a processor this Mac does not have, and one that ends with an error.
		let programs = [("foreign", Data([0xCE, 0xFA, 0xED, 0xFE, 0x12, 0, 0, 0])), ("broken", Data("#!/bin/sh\nexit 1\n".utf8)),
		                ("working", Data("#!/bin/sh\necho git version 2.50.0\n".utf8))]
		for (name, content) in programs {
			let folder = dir.appendingPathComponent(name)
			try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
			try content.write(to: folder.appendingPathComponent("git"))
			try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path + "/git")
		}
		func git(_ names: [String]) -> String? {
			LoginEnvironment(values: ["PATH": names.map { dir.path + "/" + $0 }.joined(separator: ":")], fromShell: true).workingGit(environment: [:])
		}
		XCTAssertEqual(git(["foreign", "broken", "working"]), dir.path + "/working/git")
		XCTAssertNil(git(["foreign", "broken"]))
	}

	func testFallsBackWhenTheShellFails() {
		let env = LoginEnvironment.load(shell: "/nonexistent/shell", environment: ["PATH": "/usr/bin"])
		XCTAssertFalse(env.fromShell)
		XCTAssertEqual(env.values["PATH"]?.hasPrefix("/usr/bin:/opt/homebrew/bin"), true)
	}
}
