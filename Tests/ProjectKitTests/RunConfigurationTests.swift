import AppKit
import XCTest
@testable import MinorIDE

@MainActor
final class RunConfigurationTests: XCTestCase {
	private let root = URL(fileURLWithPath: "/tmp/shop")

	private func configuration(_ kind: RunConfiguration.Kind = .file, _ target: String = "bin/import.php",
	                           _ arguments: String = "") -> RunConfiguration {
		var made = RunConfiguration()
		(made.name, made.kind, made.target, made.arguments) = ("Import", kind, target, arguments)
		return made
	}

	func testProblems() {
		XCTAssertNil(configuration("--limit 10").problem)
		XCTAssertNil(configuration(.tests, "").problem)
		XCTAssertEqual(configuration(.composerScript, "").problem, .noTarget)
		XCTAssertEqual(configuration("'open").problem, .unclosedArguments)
		XCTAssertEqual(configuration("--token abc").problem, .secretArguments)
		var made = configuration()
		made.variables = [.init(name: "A-B", value: "")]
		XCTAssertEqual(made.problem, .variableName("A-B"))
		made.variables = [.init(name: "A", value: "1"), .init(name: "A", value: "2")]
		XCTAssertEqual(made.problem, .repeatedVariable("A"))
	}

	private func configuration(_ arguments: String) -> RunConfiguration { configuration(.file, "bin/import.php", arguments) }

	func testFilesOutsideTheProjectAreRefused() {
		XCTAssertEqual(configuration().request(in: root), .file(root.appendingPathComponent("bin/import.php")))
		XCTAssertNil(configuration(.file, "../other/a.php").request(in: root))
		XCTAssertNil(configuration(.tests, "../shopping/ATest.php").request(in: root))
	}

	func testAppliedToCommands() throws {
		var script = configuration(.composerScript, "cs", "--fix 'a b'")
		script.variables = [.init(name: "DB_PASS", value: "", isSecret: true)]
		var command = ProjectRun.Command(title: "composer cs", executable: "composer", arguments: ["run-script", "cs"], directory: root)
		var service = Compose.Service(name: "php")
		service.mounts = [.init(source: "/tmp/shop", target: "/app")]
		command.container = PHPContainer(docker: "/bin/docker", service: service, root: root)
		let applied = try XCTUnwrap(script.applied(to: [command]).first)
		XCTAssertEqual(applied.title, "Import")
		XCTAssertEqual(applied.arguments, ["run-script", "cs", "--", "--fix", "a b"])
		// Only the name of the variable gets into the arguments.
		XCTAssertEqual(applied.contained().arguments.prefix(5), ["compose", "exec", "--env", "DB_PASS", "--workdir"])
		let tests = ["go test", "PHPUnit"].map { ProjectRun.Command(title: $0, executable: $0, arguments: [], directory: root) }
		XCTAssertEqual(configuration(.tests, "").applied(to: tests).map(\.title), ["Import (go test)", "Import (PHPUnit)"])
	}

	func testSecretValuesAreNeverInTheSavedConfiguration() {
		var saved = configuration()
		saved.variables = [.init(name: "API_TOKEN", value: "", isSecret: true), .init(name: "MODE", value: "dev")]
		var draft = RunConfigurationsSheet.Draft(saved)
		XCTAssertFalse(draft.isChanged)
		XCTAssertEqual(draft.stored, ["API_TOKEN": "API_TOKEN"])
		// Renamed without typing the value again, and a new one that only looks secret.
		draft.variables[0].name = "SHOP_TOKEN"
		draft.variables.append(.init(name: "DB_PASS", value: "hidden"))
		draft.variables.append(.init(name: "DATABASE_URL", value: "mysql://me:hidden@host/db"))
		draft.variables.append(.init())
		XCTAssertEqual(draft.stored, ["SHOP_TOKEN": "API_TOKEN"])
		XCTAssertEqual(draft.typed, ["DB_PASS": "hidden", "DATABASE_URL": "mysql://me:hidden@host/db"])
		XCTAssertEqual(draft.result.variables.map(\.isSecret), [true, false, true, true])
		XCTAssertFalse(draft.result.variables.contains { $0.value.contains("hidden") })
		// The user's own choice wins.
		draft.variables = [.init(name: "AUTHOR", value: "me", isDecided: true)]
		XCTAssertEqual(draft.result.variables, [.init(name: "AUTHOR", value: "me")])
	}

	func testSharing() throws {
		let project = FileManager.default.temporaryDirectory.appendingPathComponent("sharing-" + UUID().uuidString)
		defer { try? FileManager.default.removeItem(at: project) }
		let file = project.appendingPathComponent(RunConfiguration.sharedPath)
		var one = configuration(), tests = configuration(.tests, "")
		(one.name, tests.name) = ("B", "A")
		one.variables = [.init(name: "API_TOKEN", value: "", isSecret: true), .init(name: "DB_PASS", value: "root")]
		XCTAssertEqual(one.visibleSecrets, ["DB_PASS"])
		try one.save(in: project)
		XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
		one.isShared = true
		try one.save(in: project)
		try tests.save(in: project)
		XCTAssertEqual(RunConfiguration.all(in: project), [tests, one])
		XCTAssertTrue(RunConfiguration.store(project, shared: false).load() == [tests])
		XCTAssertEqual(try String(contentsOf: project.appendingPathComponent(".minoride/.gitignore"), encoding: .utf8), "local.json\n")

		// What a newer version wrote stays there, and so does the order.
		var json = try String(contentsOf: file, encoding: .utf8)
		XCTAssertFalse(json.contains("isShared"))
		json = json.replacingOccurrences(of: "[\n    {", with: "[\n    {\"kind\": \"cloud\"}, {", options: [], range: json.range(of: "[\n    {"))
		try json.write(to: file, atomically: true, encoding: .utf8)
		one.name = "C"
		try one.save(in: project)
		XCTAssertEqual(RunConfiguration.all(in: project), [tests, one])
		XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("cloud"))

		// One in both files is personal.
		var own = one
		own.isShared = false
		try RunConfiguration.store(project, shared: false).save(own)
		XCTAssertEqual(RunConfiguration.all(in: project), [tests, own])
		try own.save(in: project)
		XCTAssertTrue(RunConfiguration.store(project, shared: true).load().isEmpty)
		try own.remove(from: project)
		XCTAssertEqual(RunConfiguration.all(in: project), [tests])

		XCTAssertFalse(RunConfiguration.hidesShared(in: project))
		try "<<<<<<< HEAD".write(to: file, atomically: true, encoding: .utf8)
		XCTAssertTrue(RunConfiguration.hidesShared(in: project))
		XCTAssertThrowsError(try one.save(in: project))
		XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "<<<<<<< HEAD")
	}

	func testMenuDebugsWithOption() {
		let menu = RunConfigurationsMenu()
		menu.fill([configuration(), configuration(.tests, "")])
		XCTAssertEqual(menu.items.map(\.isAlternate), [false, true, false, false, false])
		menu.fill([])
		XCTAssertEqual(menu.items.count, 1)
	}
}
