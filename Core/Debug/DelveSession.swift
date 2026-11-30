import Foundation

/// One debug session: a `dlv dap` process of its own, reached through a Unix socket in a
/// private folder (no network port), which also receives the built program.
nonisolated public final class DelveSession: @unchecked Sendable {
	public enum Event: Sendable, Equatable {
		case output(String)
		/// The program stands: `thread` is the goroutine that stopped it, `message` says why
		/// for a panic.
		case stopped(thread: Int, reason: String, message: String?)
		/// Sent once; nothing comes after it.
		case ended(exitCode: Int?)
	}

	public struct Frame: Sendable, Equatable {
		public let id: Int
		public let function: String
		public let file: URL?
		/// 1-based.
		public let line: Int
	}

	public struct Variable: Sendable, Equatable {
		public let name: String
		public let value: String
		/// Asks for the children; 0 without any.
		public let reference: Int
	}

	public struct Goroutine: Sendable, Equatable {
		public let id: Int
		public let name: String
	}

	/// A breakpoint Delve did not set.
	public struct Rejected: Sendable, Equatable {
		/// 1-based.
		public let line: Int
		public let message: String
	}

	public enum Step: String, Sendable {
		case resume = "continue"
		case over = "next"
		case into = "stepIn"
		case out = "stepOut"
	}

	private let process: Process
	private let folder: URL
	private let target: DebugTarget
	private let events: Events
	private let lock = NSLock()
	private var client: DAPClient?
	private var stopped = false

	/// Delve starts with the target's folder as its own, where Go finds the module.
	public init(delve: String, environment: [String: String], target: DebugTarget,
	            onEvent: @escaping @Sendable (Event) -> Void) throws {
		var template = Array((NSTemporaryDirectory() as NSString).appendingPathComponent("dlv-XXXXXX").utf8CString)
		let path = template.withUnsafeMutableBufferPointer { buffer in
			buffer.baseAddress.flatMap { mkdtemp($0) }.map { String(cString: $0) }
		}
		guard let path else { throw DAPError(message: String(cString: strerror(errno))) }
		folder = URL(fileURLWithPath: path, isDirectory: true)
		self.target = DebugTarget(directory: Self.realPath(target.directory), mode: target.mode,
		                          arguments: target.arguments)
		events = Events(send: onEvent)
		process = Process()
		process.executableURL = URL(fileURLWithPath: delve)
		process.arguments = ["dap", "--listen=unix:" + path + "/s"]
		var environment = environment
		environment["PWD"] = self.target.directory.path
		process.environment = environment
		process.currentDirectoryURL = self.target.directory
		// The program inherits it: it has no keyboard input.
		process.standardInput = FileHandle.nullDevice
	}

	deinit { stop() }

	/// Builds and starts the program, with the breakpoints (files by path, 1-based lines) set
	/// before its first statement. Building has no time limit; `stop` ends it.
	public func start(breakpoints: [URL: [Breakpoint]]) async throws -> [URL: [Rejected]] {
		let client = try await connect()
		try await client.request("initialize", ["adapterID": "go", "linesStartAt1": true, "columnsStartAt1": true,
		                                        "pathFormat": "path"])
		try await client.request("launch", [
			"mode": .string(target.mode.rawValue), "program": .string(target.directory.path),
			"cwd": .string(target.directory.path), "output": .string(folder.appendingPathComponent("program").path),
			// What the program writes comes as events.
			"outputMode": "remote",
			"args": .array(target.arguments.map { .string($0) }),
		])
		var rejected: [URL: [Rejected]] = [:]
		for (file, list) in breakpoints where !list.isEmpty {
			let failed = try await setBreakpoints(file, list)
			if !failed.isEmpty { rejected[file] = failed }
		}
		try await client.request("setExceptionBreakpoints", ["filters": ["unrecovered-panic", "runtime-fatal-throw"]])
		try await client.request("configurationDone")
		return rejected
	}

	/// Replaces the breakpoints of a file (1-based lines); also while the program runs.
	public func setBreakpoints(_ file: URL, _ breakpoints: [Breakpoint]) async throws -> [Rejected] {
		let body = try await send("setBreakpoints", [
			"source": ["path": .string(Self.realPath(file).path)],
			"breakpoints": .array(breakpoints.map {
				var item: [String: JSONValue] = ["line": .number(Double($0.line))]
				if !$0.condition.isEmpty { item["condition"] = .string($0.condition) }
				return .object(item)
			}),
		])
		return zip(breakpoints, body["breakpoints"]?.arrayValue ?? []).compactMap { breakpoint, result in
			result["verified"] == true ? nil : Rejected(line: breakpoint.line, message: result["message"]?.stringValue ?? "")
		}
	}

	/// The goroutines of the stopped program.
	public func goroutines() async throws -> [Goroutine] {
		let body = try await send("threads", [:])
		return (body["threads"]?.arrayValue ?? []).compactMap { thread in
			guard let id = thread["id"]?.intValue else { return nil }
			// Delve marks the goroutine it stands on, which the choice here does not follow.
			let name = thread["name"]?.stringValue ?? ""
			return Goroutine(id: id, name: name.hasPrefix("* ") ? String(name.dropFirst(2)) : name)
		}
	}

	/// The value of an expression in a frame. Calling functions of the program, which would
	/// let it run on, is refused.
	public func evaluate(_ expression: String, frame: Int) async throws -> Variable {
		guard !Self.isCall(expression) else { throw DAPError(message: "call") }
		let body = try await send("evaluate", ["expression": .string(expression), "frameId": .number(Double(frame)),
		                                       "context": "watch"])
		return Variable(name: expression, value: body["result"]?.stringValue ?? "",
		                reference: body["variablesReference"]?.intValue ?? 0)
	}

	/// Delve reports a condition it could not evaluate like a crash, but the program can go on.
	public static func isConditionError(_ message: String) -> Bool {
		message.hasPrefix("error evaluating expression")
	}

	/// Delve's `call` command, which resumes the program.
	public static func isCall(_ expression: String) -> Bool {
		expression.firstMatch(of: /^\s*call\s/) != nil
	}

	public func stack(thread: Int) async throws -> [Frame] {
		let body = try await send("stackTrace", ["threadId": .number(Double(thread)), "startFrame": 0, "levels": 100])
		return (body["stackFrames"]?.arrayValue ?? []).compactMap { frame in
			guard let id = frame["id"]?.intValue else { return nil }
			return Frame(id: id, function: frame["name"]?.stringValue ?? "",
			             file: frame["source"]?["path"]?.stringValue.map { URL(fileURLWithPath: $0) },
			             line: frame["line"]?.intValue ?? 0)
		}
	}

	/// The arguments and local variables of a frame.
	public func variables(frame: Int) async throws -> [Variable] {
		let scopes = try await send("scopes", ["frameId": .number(Double(frame))])["scopes"]?.arrayValue ?? []
		var result: [Variable] = []
		for scope in scopes {
			guard let reference = scope["variablesReference"]?.intValue else { continue }
			result += try await variables(reference: reference)
		}
		return result
	}

	public func variables(reference: Int) async throws -> [Variable] {
		let body = try await send("variables", ["variablesReference": .number(Double(reference))])
		return (body["variables"]?.arrayValue ?? []).map {
			Variable(name: $0["name"]?.stringValue ?? "", value: $0["value"]?.stringValue ?? "",
			         reference: $0["variablesReference"]?.intValue ?? 0)
		}
	}

	public func step(_ step: Step, thread: Int) async throws {
		try await send(step.rawValue, ["threadId": .number(Double(thread))])
	}

	/// Stops a running program where it is; a `stopped` event follows.
	public func pause(thread: Int) async throws {
		try await send("pause", ["threadId": .number(Double(thread))])
	}

	/// Ends the program and Delve. Safe to call again.
	public func stop() {
		let (first, client) = lock.withLock {
			defer { stopped = true }
			return (!stopped, self.client)
		}
		guard first else { return }
		let process = process, folder = folder, events = events
		let finish: @Sendable () -> Void = {
			client?.close()
			if process.isRunning { process.terminate() }
			try? FileManager.default.removeItem(at: folder)
			events.end()
		}
		guard let client else { return finish() }
		// An adapter busy with the build does not answer.
		DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
			finish()
			DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
				if process.isRunning { kill(process.processIdentifier, SIGKILL) }
			}
		}
		Task {
			_ = try? await client.request("disconnect", ["terminateDebuggee": true])
			finish()
		}
	}

	/// For the end of the application, which cannot wait.
	public func terminate() {
		lock.withLock { stopped = true }
		if process.isRunning { process.terminate() }
		try? FileManager.default.removeItem(at: folder)
	}

	@discardableResult
	private func send(_ command: String, _ arguments: JSONValue) async throws -> JSONValue {
		guard let client = lock.withLock({ client }) else { throw DAPError.closed }
		return try await client.request(command, arguments)
	}

	private func connect() async throws -> DAPClient {
		// Delve's own messages, shown only when it does not start.
		let log = Pipe()
		process.standardOutput = log
		process.standardError = log
		let messages = Messages()
		log.fileHandleForReading.readabilityHandler = { handle in
			let data = handle.availableData
			if data.isEmpty { handle.readabilityHandler = nil } else { messages.add(data) }
		}
		try lock.withLock {
			guard !stopped else { throw DAPError.closed }
			try process.run()
		}
		let socket = folder.appendingPathComponent("s").path
		let deadline = Date().addingTimeInterval(20)
		while Date() < deadline {
			if lock.withLock({ stopped }) { throw DAPError.closed }
			if let descriptor = Self.connect(to: socket) {
				let events = events
				let client = DAPClient(descriptor: descriptor, onEvent: { events.receive($0, $1) },
				                       onClose: { events.end() })
				let keep = lock.withLock {
					if !stopped { self.client = client }
					return !stopped
				}
				guard keep else {
					client.close()
					throw DAPError.closed
				}
				return client
			}
			guard process.isRunning else { break }
			try await Task.sleep(for: .milliseconds(50))
		}
		throw DAPError(message: messages.text)
	}

	private static func connect(to path: String) -> Int32? {
		var address = sockaddr_un()
		address.sun_family = sa_family_t(AF_UNIX)
		let bytes = Array(path.utf8)
		guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
		withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
		let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
		guard descriptor >= 0 else { return nil }
		// Programs started later must not keep the session open.
		_ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
		let status = withUnsafePointer(to: &address) {
			$0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
				Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
			}
		}
		guard status == 0 else {
			close(descriptor)
			return nil
		}
		return descriptor
	}

	/// Go records the paths without symbolic links, so Delve knows files only by those.
	public static func realPath(_ url: URL) -> URL {
		guard let resolved = realpath(url.path, nil) else { return url }
		defer { free(resolved) }
		return URL(fileURLWithPath: String(cString: resolved))
	}

	/// Turns the adapter's events into the session's, ending once.
	private final class Events: @unchecked Sendable {
		private let lock = NSLock()
		private let send: @Sendable (Event) -> Void
		private var exitCode: Int?
		private var ended = false

		init(send: @escaping @Sendable (Event) -> Void) { self.send = send }

		func receive(_ name: String, _ body: JSONValue) {
			switch name {
			case "output":
				guard body["category"]?.stringValue != "telemetry", let text = body["output"]?.stringValue else { return }
				forward(.output(text))
			case "stopped":
				forward(.stopped(thread: body["threadId"]?.intValue ?? 0, reason: body["reason"]?.stringValue ?? "",
				                 message: body["text"]?.stringValue))
			case "exited":
				lock.withLock { exitCode = body["exitCode"]?.intValue }
			case "terminated":
				end()
			default:
				break
			}
		}

		private func forward(_ event: Event) {
			if !lock.withLock({ ended }) { send(event) }
		}

		func end() {
			let (first, code) = lock.withLock {
				defer { ended = true }
				return (!ended, exitCode)
			}
			if first { send(.ended(exitCode: code)) }
		}
	}

	private final class Messages: @unchecked Sendable {
		private let lock = NSLock()
		private var data = Data()
		func add(_ new: Data) { lock.withLock { if data.count < 64 << 10 { data.append(new) } } }
		var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
	}
}
