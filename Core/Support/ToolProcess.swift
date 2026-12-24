import Foundation

/// Runs an external tool to its end: an argument array (never a shell string), the given or no
/// input, both outputs collected while it runs (a full pipe would block it), a time limit and an
/// output limit.
nonisolated public enum ToolProcess {
	public struct Output: Sendable {
		public let status: Int32
		public let stdout: Data
		public let stderr: Data
	}

	/// How long a tool asked to end may take before it is killed.
	private static let killAfter: TimeInterval = 1

	/// Waits for the tool (call off the main thread). nil when it could not start, ran out of
	/// time or wrote more than `limit` bytes. `onOutput` and `onError` get the output as it comes.
	/// After Cancel it is killed in `killCancelledAfter` seconds, Git removes its lock files first.
	public static func run(_ path: String, _ arguments: [String], environment: [String: String],
	                       directory: URL? = nil, input: Data? = nil, timeout: TimeInterval, limit: Int = 256 << 20,
	                       cancel: CancelToken? = nil, killCancelledAfter: TimeInterval = 5,
	                       onOutput: (@Sendable (Data) -> Void)? = nil, onError: (@Sendable (Data) -> Void)? = nil) -> Output? {
		let process = Process()
		process.executableURL = URL(fileURLWithPath: path)
		process.arguments = arguments
		process.environment = environment
		if let directory { process.currentDirectoryURL = directory }
		if let input {
			guard let file = unlinkedFile(input) else { return nil }
			process.standardInput = file
		} else {
			process.standardInput = FileHandle.nullDevice
		}
		let out = Pipe(), err = Pipe()
		process.standardOutput = out
		process.standardError = err
		let collected = Collector(limit: limit)
		let done = DispatchSemaphore(value: 0)
		process.terminationHandler = { _ in done.signal() }
		guard (try? process.run()) != nil else { return nil }
		let pid = process.processIdentifier
		let readers = DispatchGroup()
		for (pipe, isError) in [(out, false), (err, true)] {
			let report = isError ? onError : onOutput
			// A thread of its own: a helper left running may keep the pipe open for good.
			readers.enter()
			Thread.detachNewThread {
				while true {
					let data = pipe.fileHandleForReading.availableData
					if data.isEmpty { break }
					// Only while it runs: a helper may write on when the number belongs to another process.
					if !collected.add(data, toError: isError), process.isRunning { kill(pid, SIGKILL) }
					report?(data)
				}
				readers.leave()
			}
		}
		cancel?.onCancel {
			process.terminate()
			DispatchQueue.global().asyncAfter(deadline: .now() + killCancelledAfter) {
				if process.isRunning { kill(pid, SIGKILL) }
			}
		}
		if done.wait(timeout: .now() + timeout) == .timedOut {
			process.terminate()
			// Interactive shells ignore the request.
			if done.wait(timeout: .now() + killAfter) == .timedOut { kill(pid, SIGKILL) }
			return nil
		}
		_ = readers.wait(timeout: .now() + 2)
		guard let (stdout, stderr) = collected.value else { return nil }
		return Output(status: process.terminationStatus, stdout: stdout, stderr: stderr)
	}

	/// A private file holding `data`, already deleted. Unlike a pipe it needs no writer, which a
	/// tool ending early would break.
	private static func unlinkedFile(_ data: Data) -> FileHandle? {
		let path = TemporaryFiles.url().path
		guard FileManager.default.createFile(atPath: path, contents: data, attributes: [.posixPermissions: 0o600]) else { return nil }
		defer { unlink(path) }
		return FileHandle(forReadingAtPath: path)
	}

	private final class Collector: @unchecked Sendable {
		private let lock = NSLock()
		private var out = Data(), err = Data()
		private var left: Int
		init(limit: Int) { left = limit }
		/// False once the output is over the limit.
		func add(_ data: Data, toError: Bool) -> Bool {
			lock.withLock {
				left -= data.count
				guard left >= 0 else { return false }
				if toError { err.append(data) } else { out.append(data) }
				return true
			}
		}
		var value: (Data, Data)? { lock.withLock { left >= 0 ? (out, err) : nil } }
	}
}

/// Lets another thread stop a running process (Cancel in a progress sheet).
nonisolated public final class CancelToken: @unchecked Sendable {
	private let lock = NSLock()
	private var cancelled = false
	private var handlers: [@Sendable () -> Void] = []

	public init() {}

	public var isCancelled: Bool { lock.withLock { cancelled } }

	public func cancel() {
		let list = lock.withLock {
			cancelled = true
			defer { handlers = [] }
			return handlers
		}
		list.forEach { $0() }
	}

	func onCancel(_ body: @escaping @Sendable () -> Void) {
		let now = lock.withLock {
			if cancelled { return true }
			handlers.append(body)
			return false
		}
		if now { body() }
	}
}
