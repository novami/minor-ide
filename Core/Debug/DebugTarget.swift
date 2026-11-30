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

	/// For a Go file: its package, as a program (not from a test file) or its tests.
	public init?(file: URL, tests: Bool) {
		guard file.pathExtension.lowercased() == "go" else { return nil }
		guard tests || !file.lastPathComponent.hasSuffix("_test.go") else { return nil }
		mode = tests ? .tests : .program
		directory = file.deletingLastPathComponent()
	}

	init(directory: URL, mode: Mode) {
		self.directory = directory
		self.mode = mode
	}

	/// `dlv` of the PATH, else where `go install` puts it.
	public static func delve(_ login: LoginEnvironment, home: String = NSHomeDirectory()) -> String? {
		if let found = login.which("dlv") { return found }
		let gopaths = login.values["GOPATH"].map { $0.split(separator: ":").map(String.init) } ?? [home + "/go"]
		return gopaths.filter { $0.hasPrefix("/") }.map { $0 + "/bin/dlv" }
			.first { FileManager.default.isExecutableFile(atPath: $0) }
	}
}
