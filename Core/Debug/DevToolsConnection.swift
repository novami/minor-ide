import Foundation

/// The Chrome DevTools Protocol with a program that is started here, a browser or the helper beside Node. It goes through pipes:
/// a port would let every program of this Mac control the debugged one. A message ends with a zero byte.
nonisolated final class DevToolsConnection: @unchecked Sendable {
	struct Failure: Error, Equatable, Sendable { let message: String }

	private let process = Process(), input = Pipe(), output = Pipe()
	private let lock = NSLock(), writing = NSLock(), readingErrors = DispatchGroup()
	private var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
	private var sequence = 0
	private var isClosed = false
	private let onEvent: @Sendable (_ method: String, _ parameters: JSONValue, _ session: String) -> Void
	private let onClose: @Sendable () -> Void

	/// A browser. It takes the descriptors 3 and 4. The script is fixed, `-p` ignores `BASH_ENV`, and `exec` leaves only the browser.
	convenience init(browser: URL, arguments: [String], onEvent: @escaping @Sendable (String, JSONValue, String) -> Void, onClose: @escaping @Sendable () -> Void) throws {
		let script = #"exec "$0" "$@" 3<&0 4>&1 </dev/null >/dev/null 2>&1"#
		try self.init(program: "/bin/bash", arguments: ["-p", "-c", script, browser.path, "--remote-debugging-pipe"] + arguments, onEvent: onEvent, onClose: onClose)
	}

	/// `onEvent` gets the events in the order sent and `onClose` is called once, both on the reading thread.
	/// Without an `environment` the program has that of the application. `onError` gets what it writes to its error output.
	init(program: String, arguments: [String], directory: URL? = nil, environment: [String: String]? = nil, onError: (@Sendable (String) -> Void)? = nil,
	     onEvent: @escaping @Sendable (String, JSONValue, String) -> Void, onClose: @escaping @Sendable () -> Void) throws {
		(self.onEvent, self.onClose) = (onEvent, onClose)
		process.executableURL = URL(fileURLWithPath: program)
		process.arguments = arguments
		if let directory { process.currentDirectoryURL = directory }
		if let environment { process.environment = environment }
		process.standardInput = input
		process.standardOutput = output
		let errors = onError.map { _ in Pipe() }
		if let errors { process.standardError = errors } else { process.standardError = FileHandle.nullDevice }
		// A write to a program that ended must fail, not kill the app with SIGPIPE.
		_ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
		do { try process.run() } catch { throw Failure(message: error.localizedDescription) }
		// Otherwise the end of the program would never show.
		try? output.fileHandleForWriting.close()
		try? input.fileHandleForReading.close()
		if let errors, let onError {
			try? errors.fileHandleForWriting.close()
			readingErrors.enter()
			Thread.detachNewThread { [readingErrors] in
				defer { readingErrors.leave() }
				while true {
					let data = errors.fileHandleForReading.availableData
					if data.isEmpty { return }
					onError(String(decoding: data, as: UTF8.self))
				}
			}
		}
	}

	/// Call once, when the events have where to go.
	func listen() { Thread.detachNewThread { self.read() } }

	func terminate() { if process.isRunning { process.terminate() } }

	/// Says that nothing more comes.
	func closeInput() { writing.withLock { try? input.fileHandleForWriting.close() } }

	/// Without waiting for an answer.
	func send(_ method: String, _ parameters: JSONValue = [:], session: String = "") {
		let id = lock.withLock {
			sequence += 1
			return sequence
		}
		_ = write(id, method, parameters, session)
	}

	@discardableResult
	func request(_ method: String, _ parameters: JSONValue = [:], session: String = "") async throws -> JSONValue {
		try await withCheckedThrowingContinuation { continuation in
			let id: Int? = lock.withLock {
				guard !isClosed else { return nil }
				sequence += 1
				pending[sequence] = continuation
				return sequence
			}
			guard let id else { return continuation.resume(throwing: Failure(message: "")) }
			if !write(id, method, parameters, session) { lock.withLock { pending.removeValue(forKey: id) }?.resume(throwing: Failure(message: "")) }
		}
	}

	private func write(_ id: Int, _ method: String, _ parameters: JSONValue, _ session: String) -> Bool {
		var message: [String: JSONValue] = ["id": .number(Double(id)), "method": .string(method), "params": parameters]
		if !session.isEmpty { message["sessionId"] = .string(session) }
		guard let body = try? JSONEncoder().encode(JSONValue.object(message)) else { return false }
		return writing.withLock { (try? input.fileHandleForWriting.write(contentsOf: body + [0])) != nil }
	}

	private func read() {
		var buffer = Data(), checked = 0
		while true {
			let data = output.fileHandleForReading.availableData
			if data.isEmpty { break }
			buffer.append(data)
			var start = buffer.startIndex
			while let end = buffer[max(start, buffer.startIndex + checked)...].firstIndex(of: 0) {
				dispatch(buffer[start..<end])
				start = end + 1
			}
			buffer = Data(buffer[start...])
			checked = buffer.count
		}
		let waiting = lock.withLock {
			isClosed = true
			defer { pending = [:] }
			return Array(pending.values)
		}
		for continuation in waiting { continuation.resume(throwing: Failure(message: "")) }
		// The reason of the end comes before it.
		_ = readingErrors.wait(timeout: .now() + 1)
		onClose()
	}

	private func dispatch(_ body: Data) {
		guard let message = try? JSONDecoder().decode(JSONValue.self, from: body) else { return }
		if let id = message["id"]?.intValue {
			guard let continuation = lock.withLock({ pending.removeValue(forKey: id) }) else { return }
			if let error = message["error"] {
				continuation.resume(throwing: Failure(message: error["message"]?.stringValue ?? ""))
			} else {
				continuation.resume(returning: message["result"] ?? .null)
			}
		} else if let method = message["method"]?.stringValue {
			onEvent(method, message["params"] ?? .null, message["sessionId"]?.stringValue ?? "")
		}
	}
}
