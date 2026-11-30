import Foundation

/// What Delve builds and starts: the program of a folder or the tests of its package.
nonisolated public struct DebugTarget: Equatable, Sendable {
	public enum Mode: String, Sendable {
		/// The program, as `go run .` would.
		case program = "debug"
		case tests = "test"
	}

	public let mode: Mode
	public let directory: URL
	/// What the built program is started with.
	public private(set) var arguments: [String] = []
	/// The user wants the arguments neither stored nor shown.
	public private(set) var hidesArguments = false

	/// For a Go file: its package, as a program (not from a test file) or its tests.
	public init?(file: URL, tests: Bool) {
		guard file.pathExtension.lowercased() == "go" else { return nil }
		guard tests || !file.lastPathComponent.hasSuffix("_test.go") else { return nil }
		mode = tests ? .tests : .program
		directory = file.deletingLastPathComponent()
	}

	init(directory: URL, mode: Mode, arguments: [String]) {
		self.directory = directory
		self.mode = mode
		self.arguments = arguments
	}

	public func with(arguments: [String], hidden: Bool = false) -> DebugTarget {
		var target = DebugTarget(directory: directory, mode: mode, arguments: arguments)
		target.hidesArguments = hidden
		return target
	}

	/// The test of the file's package around `line` (0-based) of its source, or the subtest.
	public static func test(in source: String, line: Int, file: URL) -> DebugTarget? {
		guard let pattern = GoTestLocator.pattern(in: source, line: line) else { return nil }
		return DebugTarget(file: file, tests: true)?.with(arguments: ["-test.run", pattern, "-test.v"])
	}

	/// `dlv` of the PATH, else where `go install` puts it.
	public static func delve(_ login: LoginEnvironment, home: String = NSHomeDirectory()) -> String? {
		if let found = login.which("dlv") { return found }
		let gopaths = login.values["GOPATH"].map { $0.split(separator: ":").map(String.init) } ?? [home + "/go"]
		return gopaths.filter { $0.hasPrefix("/") }.map { $0 + "/bin/dlv" }
			.first { FileManager.default.isExecutableFile(atPath: $0) }
	}
}
