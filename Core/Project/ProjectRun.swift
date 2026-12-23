import Foundation

/// What Run starts for a project: the program, the tests and Composer. It only reads files.
/// The commands run code of the project, so callers start them for a trusted project only.
nonisolated public enum ProjectRun {
	public struct Command: Equatable, Sendable {
		/// Names the terminal tab, a command with the same title takes the tab over.
		public let title: String
		public let executable: String
		public let arguments: [String]
		public let directory: URL
		/// Set for a test run, whose failures can be listed.
		public var suite: Suite?
		/// Set for a PHP command that runs in a Compose service.
		public var container: PHPContainer?
		/// Names of the environment variables the user set for the command. A container gets their
		/// values from the environment of `docker`, never from its arguments.
		public var variables: [String] = []
		/// Whether to find out which lines the tests run.
		public var measuresCoverage = false

		/// The same command under another name, with more arguments.
		func named(_ title: String, adding more: [String]) -> Command {
			Command(title: title, executable: executable, arguments: arguments + more, directory: directory, suite: suite,
			        container: container, variables: variables)
		}

		/// What the terminal starts: the command itself, or `docker` running it in its service.
		public func contained() -> Command {
			guard let container else { return self }
			return Command(title: title, executable: container.docker,
			               arguments: container.arguments(executable, arguments, terminal: true, variables: variables),
			               directory: directory, suite: suite, container: container)
		}

		/// Whether it needs PHP: Composer, a PHP file or its tests.
		public var needsPHP: Bool { suite == .phpunit || suite == .tester || ["php", "composer"].contains(executable) }

		/// The same run, which also writes what `TestCoverage` reads into `report`. PHP needs the PCOV
		/// or Xdebug extension for it.
		public func measuring(to report: URL) -> Command {
			var command = self, more: [String] = []
			switch suite {
			case .go: more = ["-coverprofile=" + report.path]
			case .phpunit: more = ["--coverage-clover", report.path]
			case .tester:
				// Without a folder Nette Tester takes the one its measured files share.
				let sources = ["src", "app"].map { directory.appendingPathComponent($0).path }
					.filter { FileManager.default.fileExists(atPath: $0) }
				more = ["--coverage", report.path] + sources.flatMap { ["--coverage-src", $0] }
			case nil: return self
			}
			// The options of PHPUnit and Nette Tester come before the tests, those of `go test` after the packages.
			let arguments = suite == .go ? arguments + more : more + arguments
			command = Command(title: title, executable: executable, arguments: arguments, directory: directory, suite: suite,
			                  container: container, variables: variables)
			// Xdebug measures only in this mode, PCOV does not mind.
			if suite != .go { command.variables.append(Self.xdebugMode.name) }
			return command
		}

		/// To be in the environment of a PHP command that measures.
		public static let xdebugMode = (name: "XDEBUG_MODE", value: "coverage")

		/// The same run, which also writes what `TestReport` reads into `report`.
		public func reporting(to report: URL) -> Command {
			var executable = executable
			var arguments = arguments
			switch suite {
			case .go:
				// `go test` has no report beside its text output, so `tee` keeps a copy of it.
				// The script is fixed (the report is its `$0`, the command its arguments), `-p`
				// ignores `BASH_ENV`, and the processes stay in the group the terminal ends.
				let script = #"set -o pipefail; "$@" 2>&1 | /usr/bin/tee "$0""#
				arguments = ["-p", "-c", script, report.path, executable] + arguments
				executable = "/bin/bash"
			case .phpunit:
				arguments = ["--log-junit", report.path] + arguments
			case .tester:
				arguments = ["-o", "console", "-o", "junit:" + report.path] + arguments
			case nil:
				break
			}
			return Command(title: title, executable: executable, arguments: arguments, directory: directory, suite: suite,
			               container: container, variables: variables)
		}
	}

	public enum Suite: Sendable {
		case go, phpunit, tester
	}

	public enum Request: Equatable, Sendable {
		case file(URL)
		case tests
		/// All tests, with the lines they run.
		case coverage
		case testFile(URL)
		/// `install`, `update`.
		case composer(String)
		case composerScript(String)
		/// Adds a package the project needs for development only.
		case composerRequire(String)
	}

	public enum Failure: Error, Equatable {
		/// A program that is neither in the project nor on the PATH.
		case notFound(String)
		case noTests
		case notRunnable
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
		guard let data = BoundedRead.data(root.appendingPathComponent("composer.json"), limit: PHPAutoload.maxManifestSize),
		      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
		      let scripts = object["scripts"] as? [String: Any] else { return [] }
		return scripts.keys.filter { name in
			!["-", "pre-", "post-"].contains { name.hasPrefix($0) }
		}.sorted()
	}

	/// The commands of a request. Several when the project has more than one kind of tests.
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
		case .coverage:
			return try build(.tests, root: root, which: which).map { command in
				var command = command
				command.measuresCoverage = true
				return command
			}
		case .tests:
			let found = suites(root)
			guard !found.isEmpty else { throw .noTests }
			return try found.map { suite throws(Failure) in
				switch suite {
				case .go:
					Command(title: "go test", executable: try tool("go"), arguments: ["test", "./..."], directory: root,
					        suite: .go)
				case .phpunit:
					Command(title: "PHPUnit", executable: vendor("phpunit"),
					        arguments: hasPHPUnitConfiguration(root) ? [] : ["tests"], directory: root, suite: .phpunit)
				case .tester:
					Command(title: "Nette Tester", executable: vendor("tester"), arguments: ["-C", "tests"], directory: root,
					        suite: .tester)
				}
			}
		case .testFile(let file):
			let name = file.lastPathComponent
			switch suite(of: file, root: root) {
			case .go:
				let folder = file.deletingLastPathComponent()
				return [Command(title: "go test " + folder.lastPathComponent, executable: try tool("go"),
				                arguments: ["test", "."], directory: folder, suite: .go)]
			case .phpunit:
				return [Command(title: "PHPUnit " + name, executable: vendor("phpunit"), arguments: [file.path], directory: root,
				                suite: .phpunit)]
			case .tester:
				return [Command(title: "Nette Tester " + name, executable: vendor("tester"),
				                arguments: ["-C", file.path], directory: root, suite: .tester)]
			case nil: throw .noTests
			}
		case .composer(let action):
			return [Command(title: "composer " + action, executable: try tool("composer"), arguments: [action], directory: root)]
		case .composerScript(let name):
			guard composerScripts(root).contains(name) else { throw .notRunnable }
			return [Command(title: "composer " + name, executable: try tool("composer"),
			                arguments: ["run-script", name], directory: root)]
		case .composerRequire(let package):
			return [Command(title: "composer require", executable: try tool("composer"),
			                arguments: ["require", "--dev", package], directory: root)]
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
