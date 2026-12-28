import Foundation

/// What Run starts for a project: the program, the tests and Composer. It only reads files.
/// The commands run code of the project, so callers start them for a trusted project only.
nonisolated public enum ProjectRun {
	public struct Command: Equatable, Sendable {
		/// Names the terminal tab, a command with the same title takes the tab over.
		public let title: String
		public let executable: String
		public private(set) var arguments: [String]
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

		/// Whether it needs Node: its scripts and their tests. They run where the packages were installed.
		public var needsNode: Bool { suite == .vitest || ["node", "tsx"].contains((executable as NSString).lastPathComponent) }

		/// The same run for a debugger. A test may stand as long as it takes, and each file of tests is a process, which has
		/// a debugger of its own, unlike a thread.
		public func debugging() -> Command {
			guard suite == .vitest else { return self }
			var command = self
			command.arguments += ["--pool=forks", "--testTimeout=0", "--hookTimeout=0", "--coverage.enabled=false"]
			return command
		}

		/// The same run, which also writes what `TestCoverage` reads into `report`. PHP needs the PCOV
		/// or Xdebug extension for it.
		public func measuring(to report: URL) -> Command {
			var command = self, more: [String] = []
			let sources = ["src", "app"].map { directory.appendingPathComponent($0).path }.filter { FileManager.default.fileExists(atPath: $0) }
			switch suite {
			case .go: more = ["-coverprofile=" + report.path]
			case .phpunit:
				// Without a list of sources PHPUnit measures nothing.
				let sources = ProjectRun.namesPHPUnitSources(directory) ? [] : sources
				more = ["--coverage-clover", report.path] + sources.flatMap { ["--coverage-filter", $0] }
			case .tester:
				// Without a folder Nette Tester takes the one its measured files share.
				more = ["--coverage", report.path] + sources.flatMap { ["--coverage-src", $0] }
			case .vitest:
				// The folder is emptied by Vitest, so nothing else may be in it.
				more = ["--coverage.enabled", "--coverage.reportOnFailure", "--coverage.reporter=clover", "--coverage.reportsDirectory=" + report.path]
			case nil: return self
			}
			// The options of PHPUnit and Nette Tester come before the tests, the others after them.
			let arguments = suite == .go || suite == .vitest ? arguments + more : more + arguments
			command = Command(title: title, executable: executable, arguments: arguments, directory: directory, suite: suite,
			                  container: container, variables: variables)
			// Xdebug measures only in this mode, PCOV does not mind.
			if needsPHP { command.variables.append(Self.xdebugMode.name) }
			return command
		}

		/// Where the lines are written when measuring to `report`, in which Vitest makes a folder.
		public func coverageFile(in report: String) -> String { suite == .vitest ? report + "/clover.xml" : report }

		/// The run of the tests that failed only. All of them when a failure does not name its test.
		public func rerunning(_ failures: [TestFailure]) -> Command {
			var arguments = arguments
			switch suite {
			case .go:
				// Compiler errors are named by their file.
				let names = Set(failures.map { String($0.name.prefix { $0 != "/" }) })
				guard !names.isEmpty, names.allSatisfy({ $0.wholeMatch(of: #/(Test|Example|Fuzz)\w*/#) != nil }) else { return self }
				arguments = ["test", "-run", Self.pattern(names.sorted())]
				let folders = failures.map { $0.file?.deletingLastPathComponent().standardizedFileURL.path }
				let own = directory.standardizedFileURL.path
				// Without the place of every test the packages are those of the run.
				if folders.contains(where: { $0.map { $0 == own || $0.hasPrefix(own + "/") } != true }) {
					arguments += self.arguments.dropFirst()
				} else {
					arguments += Set(folders.compactMap { $0 }).sorted().map { "." + $0.dropFirst(own.count) }
				}
			case .phpunit:
				let names = Set(failures.map(\.name))
				guard !names.isEmpty, names.allSatisfy({ $0.contains("::") }) else { return self }
				arguments = ["--filter", "/\\b(" + names.sorted().map(NSRegularExpression.escapedPattern).joined(separator: "|") + ")$/"] + arguments
			case .tester:
				let files = Set(failures.compactMap(\.file?.path))
				guard !files.isEmpty, failures.allSatisfy({ $0.file != nil }) else { return self }
				arguments = ["-C"] + files.sorted()
			case .vitest:
				let files = Set(failures.compactMap(\.file?.path)), patterns = Set(failures.map { JSTests.pattern(ofReported: $0.name) })
				guard !files.isEmpty, failures.allSatisfy({ $0.file != nil }) else { return self }
				arguments = ["run"] + files.sorted() + ["--testNamePattern=" + patterns.sorted().joined(separator: "|")]
			case nil: return self
			}
			return Command(title: title, executable: executable, arguments: arguments, directory: directory, suite: suite,
			               container: container, variables: variables)
		}

		/// For `go test -run`.
		static func pattern(_ names: [String]) -> String { names.count == 1 ? "^\(names[0])$" : "^(\(names.joined(separator: "|")))$" }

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
			case .vitest:
				arguments += ["--reporter=default", "--reporter=junit", "--outputFile.junit=" + report.path]
			case nil:
				break
			}
			return Command(title: title, executable: executable, arguments: arguments, directory: directory, suite: suite,
			               container: container, variables: variables)
		}
	}

	public enum Suite: Sendable {
		case go, phpunit, tester, vitest
	}

	public enum Request: Equatable, Sendable {
		case file(URL)
		case tests
		/// All tests, with the lines they run.
		case coverage
		case testFile(URL)
		/// One test function or method of a file.
		case test(URL, name: String)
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
		(["go", "php", "phpt"].contains(file.pathExtension.lowercased()) && !file.lastPathComponent.hasSuffix("_test.go")) || isScript(file)
	}

	/// Whether Node runs the file. Newer versions read TypeScript themselves.
	public static func isScript(_ file: URL) -> Bool {
		let name = file.lastPathComponent
		return ["js", "mjs", "cjs", "ts", "mts", "cts"].contains(file.pathExtension.lowercased()) && !JSTests.isTestFile(name) && !name.contains(".d.")
	}

	/// Whether the tests of the file are of Vitest.
	public static func isVitest(_ file: URL, root: URL) -> Bool { suite(of: file, root: root) == .vitest }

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
		func vitest(_ file: URL, _ more: [String] = []) throws(Failure) -> [Command] {
			guard let package = NodePackage.having("vitest", near: file, in: root) else { throw .noTests }
			return [Command(title: "Vitest " + file.lastPathComponent, executable: package.program("vitest").path, arguments: ["run", file.path] + more,
			                directory: package.folder, suite: .vitest)]
		}
		func vendor(_ name: String) -> String { root.appendingPathComponent("vendor/bin/" + name).path }

		switch request {
		case .file(let file):
			guard canRun(file) else { throw .notRunnable }
			if file.pathExtension.lowercased() == "go" {
				// Every scratch is a program of its own, with the modules of the project.
				if ScratchFiles.contains(file) {
					return [Command(title: "go run " + file.lastPathComponent, executable: try tool("go"), arguments: ["run", file.path], directory: root)]
				}
				// The package of the file: its other files are part of the program.
				let folder = file.deletingLastPathComponent()
				return [Command(title: "go run " + folder.lastPathComponent, executable: try tool("go"),
				                arguments: ["run", "."], directory: folder)]
			}
			if isScript(file) { return [try script(file, root: root, which: which)] }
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
			var commands: [Command] = []
			for suite in found {
				switch suite {
				case .go:
					let go = try tool("go")
					commands += GoModules.folders(root).map { folder in
						Command(title: folder.isEmpty ? "go test" : "go test " + folder, executable: go, arguments: ["test", "./..."],
						        directory: folder.isEmpty ? root : root.appendingPathComponent(folder), suite: .go)
					}
				case .phpunit:
					commands.append(Command(title: "PHPUnit", executable: vendor("phpunit"),
					                        arguments: hasPHPUnitConfiguration(root) ? [] : ["tests"], directory: root, suite: .phpunit))
				case .tester:
					commands.append(Command(title: "Nette Tester", executable: vendor("tester"), arguments: ["-C", "tests"], directory: root,
					                        suite: .tester))
				case .vitest:
					commands += NodePackage.all(with: "vitest", in: root).map { package in
						let name = package.name(in: root)
						return Command(title: name.isEmpty ? "Vitest" : "Vitest " + name, executable: package.program("vitest").path, arguments: ["run"],
						               directory: package.folder, suite: .vitest)
					}
				}
			}
			return commands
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
			case .vitest: return try vitest(file)
			case nil: throw .noTests
			}
		case .test(let file, let name):
			if suite(of: file, root: root) == .vitest { return try vitest(file, ["--testNamePattern=" + name]) }
			// It comes from the text of the file.
			guard name.wholeMatch(of: #/[\w\x{80}-\x{10FFFF}]+/#) != nil else { throw .noTests }
			switch suite(of: file, root: root) {
			case .go:
				return [Command(title: "go test " + name, executable: try tool("go"),
				                arguments: ["test", "-run", Command.pattern([name]), "."],
				                directory: file.deletingLastPathComponent(), suite: .go)]
			case .phpunit:
				return [Command(title: "PHPUnit " + name, executable: vendor("phpunit"),
				                arguments: ["--filter", "/::" + name + "( with data set .*)?$/", file.path], directory: root, suite: .phpunit)]
			case .tester:
				// Tester itself starts whole files, its `TestCase` takes the method.
				return [Command(title: "php " + file.lastPathComponent + " " + name, executable: try tool("php"),
				                arguments: [file.path, "--method=" + name], directory: root)]
			case .vitest, nil: throw .noTests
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

	/// In the folder of its package, by `tsx` when the package has it for TypeScript.
	private static func script(_ file: URL, root: URL, which: (String) -> String?) throws(Failure) -> Command {
		let folder = TypeScriptServer.nearest(["package.json"], to: file, in: root)?.deletingLastPathComponent() ?? root
		if ["ts", "mts", "cts"].contains(file.pathExtension.lowercased()), let package = NodePackage.having("tsx", near: file, in: root) {
			return Command(title: "tsx " + file.lastPathComponent, executable: package.program("tsx").path, arguments: [file.path], directory: folder)
		}
		// A container has a Node of its own.
		guard let node = NodePackage(folder: folder).isInstalledForLinux ? "node" : which("node") else { throw .notFound("node") }
		return Command(title: "node " + file.lastPathComponent, executable: node, arguments: [file.path], directory: folder)
	}

	/// The kinds of tests the whole project has.
	private static func suites(_ root: URL) -> [Suite] {
		var found: [Suite] = []
		if !GoModules.folders(root).isEmpty { found.append(.go) }
		let tests = exists(root, "tests")
		let tester = tests && isExecutable(root, "vendor/bin/tester")
		// Without a configuration PHPUnit may be there only because a package needs it.
		if isExecutable(root, "vendor/bin/phpunit"), hasPHPUnitConfiguration(root) || (tests && !tester) { found.append(.phpunit) }
		if tester { found.append(.tester) }
		if !NodePackage.all(with: "vitest", in: root).isEmpty { found.append(.vitest) }
		return found
	}

	private static func suite(of file: URL, root: URL) -> Suite? {
		let name = file.lastPathComponent
		if file.pathExtension.lowercased() == "go" { return .go }
		if JSTests.isTestFile(name) { return NodePackage.having("vitest", near: file, in: root) == nil ? nil : .vitest }
		let phpt = file.pathExtension.lowercased() == "phpt"
		guard phpt || name.hasSuffix("Test.php") else { return nil }
		if !phpt, isExecutable(root, "vendor/bin/phpunit") { return .phpunit }
		return isExecutable(root, "vendor/bin/tester") ? .tester : nil
	}

	private static func hasPHPUnitConfiguration(_ root: URL) -> Bool {
		phpunitConfigurations.contains { exists(root, $0) }
	}

	/// Whether the configuration says which files to measure. The first one found is the one PHPUnit reads.
	private static func namesPHPUnitSources(_ root: URL) -> Bool {
		guard let name = phpunitConfigurations.first(where: { exists(root, $0) }), let text = BoundedRead.text(root.appendingPathComponent(name)) else { return false }
		let live = text.replacing(#/<!--.*?-->/#.dotMatchesNewlines(), with: "")
		return live.contains(#/<(include|whitelist)[\s>]/#)
	}

	private static func exists(_ root: URL, _ path: String) -> Bool {
		FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path)
	}

	private static func isExecutable(_ root: URL, _ path: String) -> Bool {
		FileManager.default.isExecutableFile(atPath: root.appendingPathComponent(path).path)
	}
}
