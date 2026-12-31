import Foundation

/// What a debug session tells the debugger, whichever program is behind it (Delve for Go, Xdebug for PHP).
nonisolated public enum DebugEvent: Sendable, Equatable {
	case output(String)
	/// What the debugger itself says, a line of its own also after a program that did not end its last one.
	case note(String)
	/// The program stands: `thread` is the goroutine that stopped it, `message` says why
	/// for a panic or an exception.
	case stopped(thread: Int, reason: String, message: String?)
	/// Xdebug listens and no program has connected yet (also again after a script ended).
	case waiting(port: Int)
	/// A program connected and runs.
	case connected
	/// Sent once. Nothing comes after it.
	case ended(exitCode: Int?)
}

nonisolated public struct DebugFrame: Sendable, Equatable {
	public let id: Int
	public let function: String
	public let file: URL?
	/// 1-based.
	public let line: Int

	public init(id: Int, function: String, file: URL?, line: Int) {
		(self.id, self.function, self.file, self.line) = (id, function, file, line)
	}
}

nonisolated public struct DebugVariable: Sendable, Equatable {
	public let name: String
	public let value: String
	/// Asks for the children; 0 without any.
	public let reference: Int
	/// Where a new value goes, nil when it cannot be changed.
	public let target: DebugValueTarget?

	public init(name: String, value: String, reference: Int, target: DebugValueTarget? = nil) {
		(self.name, self.value, self.reference, self.target) = (name, value, reference, target)
	}
}

/// A variable, item or property of the stopped program that takes another value.
nonisolated public struct DebugValueTarget: Sendable, Equatable {
	/// As the program writes it, `$list['x']`.
	public let name: String
	public let context: Int
	public let frame: Int
	/// The present value as code to start editing from, empty when it is not known whole.
	public let literal: String
}

/// A breakpoint the program did not set.
nonisolated public struct DebugRejected: Sendable, Equatable {
	/// 1-based.
	public let line: Int
	public let message: String

	public init(line: Int, message: String) { (self.line, self.message) = (line, message) }
}

nonisolated public enum DebugStep: String, Sendable {
	case resume = "continue"
	case over = "next"
	case into = "stepIn"
	case out = "stepOut"
}

/// What the debugger needs of a session, so that Go and PHP share the panel.
nonisolated public protocol DebugBackend: AnyObject, Sendable {
	func setBreakpoints(_ file: URL, _ breakpoints: [Breakpoint]) async throws -> [DebugRejected]
	func stack(thread: Int) async throws -> [DebugFrame]
	func variables(frame: Int) async throws -> [DebugVariable]
	func variables(reference: Int) async throws -> [DebugVariable]
	func evaluate(_ expression: String, frame: Int) async throws -> DebugVariable
	func step(_ step: DebugStep, thread: Int) async throws
	func pause(thread: Int) async throws
	func stop()
	func terminate()
}

/// A session whose stopped program takes new values of its variables, and which stops where an exception is thrown.
nonisolated public protocol DebugValueBackend: DebugBackend {
	func setValue(_ value: String, of target: DebugValueTarget) async throws
	func setStopsOnExceptions(_ stops: Bool) async throws
}
