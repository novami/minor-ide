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

	public func with(arguments: [String]) -> DebugTarget {
		DebugTarget(directory: directory, mode: mode, arguments: arguments)
	}

	/// One test of the file's package.
	public static func test(_ name: String, file: URL) -> DebugTarget? {
		DebugTarget(file: file, tests: true)?.with(arguments: ["-test.run", "^\(name)$", "-test.v"])
	}

	/// The test whose declaration is the last `func` at or above `line` (0-based) of
	/// formatted source.
	public static func testName(in source: String, line: Int) -> String? {
		let lines = source.split(separator: "\n", omittingEmptySubsequences: false).prefix(max(0, line) + 1)
		guard let declaration = lines.last(where: { $0.hasPrefix("func ") }), !declaration.contains("testing.M"),
		      let match = declaration.firstMatch(of: /^func (Test(?:[\p{Lu}\p{N}_][\p{L}\p{N}_]*)?)\(/) else { return nil }
		return String(match.1)
	}

	/// `dlv` of the PATH, else where `go install` puts it.
	public static func delve(_ login: LoginEnvironment, home: String = NSHomeDirectory()) -> String? {
		if let found = login.which("dlv") { return found }
		let gopaths = login.values["GOPATH"].map { $0.split(separator: ":").map(String.init) } ?? [home + "/go"]
		return gopaths.filter { $0.hasPrefix("/") }.map { $0 + "/bin/dlv" }
			.first { FileManager.default.isExecutableFile(atPath: $0) }
	}
}
