import Foundation

/// What Run starts for a project: the program, the tests and Composer. It only reads files;
/// the commands run code of the project, so callers start them for a trusted project only.
nonisolated public enum ProjectRun {
	public struct Command: Equatable, Sendable {
		/// Names the terminal tab; a command with the same title takes the tab over.
		public let title: String
		public let executable: String
		public let arguments: [String]
		public let directory: URL
	}

	public enum Request: Equatable, Sendable {
		case file(URL)
		case tests
		case testFile(URL)
		/// `install`, `update`.
		case composer(String)
		case composerScript(String)
	}

	public enum Failure: Error, Equatable {
		/// A program that is neither in the project nor on the PATH.
		case notFound(String)
		case noTests
		case notRunnable
	}

	private enum Suite {
		case go, phpunit, tester
	}

	private static let phpunitConfigurations = ["phpunit.xml", "phpunit.xml.dist", "phpunit.dist.xml"]

	public static func canRun(_ file: URL) -> Bool {
		["go", "php", "phpt"].contains(file.pathExtension.lowercased()) && !file.lastPathComponent.hasSuffix("_test.go")
	}

	public static func canTest(_ root: URL) -> Bool { !suites(root).isEmpty }

	public static func canTest(file: URL, root: URL) -> Bool { suite(of: file, root: root) != nil }

	public static func isComposerProject(_ root: URL) -> Bool { exists(root, "composer.json") }

	/// The scripts of `composer.json` that are meant to be started by name, not by an event.
	public static func composerScripts(_ root: URL) -> [String] {
		guard let data = try? Data(contentsOf: root.appendingPathComponent("composer.json")),
		      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
		      let scripts = object["scripts"] as? [String: Any] else { return [] }
		return scripts.keys.filter { name in
			!["-", "pre-", "post-"].contains { name.hasPrefix($0) }
		}.sorted()
	}

	/// The commands of a request; several when the project has more than one kind of tests.
	public static func commands(_ request: Request, root: URL, which: (String) -> String?) -> Result<[Command], Failure> {
		do {
			return .success(try build(request, root: root, which: which))
		} catch {
			return .failure(error)
		}
	}

	private static func build(_ request: Request, root: URL,
	                          which: (String) -> String?) throws(Failure) -> [Command] {
		func tool(_ name: String) throws(Failure) -> String {
			guard let path = which(name) else { throw .notFound(name) }
			return path
		}
		func vendor(_ name: String) -> String { root.appendingPathComponent("vendor/bin/" + name).path }

		switch request {
		case .file(let file):
			guard canRun(file) else { throw .notRunnable }
			if file.pathExtension.lowercased() == "go" {
				// The package of the file: its other files are part of the program.
				let folder = file.deletingLastPathComponent()
				return [Command(title: "go run " + folder.lastPathComponent, executable: try tool("go"),
				                arguments: ["run", "."], directory: folder)]
			}
			return [Command(title: "php " + file.lastPathComponent, executable: try tool("php"),
			                arguments: [file.path], directory: root)]
		case .tests:
			let found = suites(root)
			guard !found.isEmpty else { throw .noTests }
			return try found.map { suite throws(Failure) in
				switch suite {
				case .go:
					Command(title: "go test", executable: try tool("go"), arguments: ["test", "./..."], directory: root)
				case .phpunit:
					Command(title: "PHPUnit", executable: vendor("phpunit"),
					        arguments: hasPHPUnitConfiguration(root) ? [] : ["tests"], directory: root)
				case .tester:
					Command(title: "Nette Tester", executable: vendor("tester"), arguments: ["-C", "tests"], directory: root)
				}
			}
		case .testFile(let file):
			let name = file.lastPathComponent
			switch suite(of: file, root: root) {
			case .go:
				let folder = file.deletingLastPathComponent()
				return [Command(title: "go test " + folder.lastPathComponent, executable: try tool("go"),
				                arguments: ["test", "."], directory: folder)]
			case .phpunit:
				return [Command(title: "PHPUnit " + name, executable: vendor("phpunit"), arguments: [file.path], directory: root)]
			case .tester:
				return [Command(title: "Nette Tester " + name, executable: vendor("tester"),
				                arguments: ["-C", file.path], directory: root)]
			case nil: throw .noTests
			}
		case .composer(let action):
			return [Command(title: "composer " + action, executable: try tool("composer"), arguments: [action], directory: root)]
		case .composerScript(let name):
			guard composerScripts(root).contains(name) else { throw .notRunnable }
			return [Command(title: "composer " + name, executable: try tool("composer"),
			                arguments: ["run-script", name], directory: root)]
		}
	}

	/// The kinds of tests the whole project has.
	private static func suites(_ root: URL) -> [Suite] {
		var found: [Suite] = []
		if exists(root, "go.mod") { found.append(.go) }
		let tests = exists(root, "tests")
		let tester = tests && isExecutable(root, "vendor/bin/tester")
		// Without a configuration PHPUnit may be there only because a package needs it.
		if isExecutable(root, "vendor/bin/phpunit"), hasPHPUnitConfiguration(root) || (tests && !tester) { found.append(.phpunit) }
		if tester { found.append(.tester) }
		return found
	}

	private static func suite(of file: URL, root: URL) -> Suite? {
		let name = file.lastPathComponent
		if file.pathExtension.lowercased() == "go" { return .go }
		let phpt = file.pathExtension.lowercased() == "phpt"
		guard phpt || name.hasSuffix("Test.php") else { return nil }
		if !phpt, isExecutable(root, "vendor/bin/phpunit") { return .phpunit }
		return isExecutable(root, "vendor/bin/tester") ? .tester : nil
	}

	private static func hasPHPUnitConfiguration(_ root: URL) -> Bool {
		phpunitConfigurations.contains { exists(root, $0) }
	}

	private static func exists(_ root: URL, _ path: String) -> Bool {
		FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path)
	}

	private static func isExecutable(_ root: URL, _ path: String) -> Bool {
		FileManager.default.isExecutableFile(atPath: root.appendingPathComponent(path).path)
	}
}
