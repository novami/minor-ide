import Foundation

/// One Xdebug debugging run. The IDE listens on a loopback port and Xdebug of the PHP program connects
/// to it (DBGp). The program is started here (`launch`) or by something else (a browser request, a
/// container: listen only, and the session waits for the next connection after a script ended).
/// Nothing but the loopback interface listens, and only one connection is taken at a time.
nonisolated public final class XdebugSession: DebugValueBackend, @unchecked Sendable {
	/// The program to start, built once the port is known.
	public struct Launch: Sendable {
		public let executable: String
		public let arguments: [String]
		public let directory: URL
		public let environment: [String: String]

		public init(executable: String, arguments: [String], directory: URL, environment: [String: String]) {
			(self.executable, self.arguments, self.directory, self.environment) = (executable, arguments, directory, environment)
		}
	}

	public struct Failure: Error, Equatable, Sendable { public let message: String }

	private let port: UInt16
	private let mappings: [PathMapping]
	private let launch: (@Sendable (Int) -> Launch)?
	private let onEvent: @Sendable (DebugEvent) -> Void
	private let lock = NSLock()
	private var listener: Int32 = -1
	private var connection: Connection?
	private var process: Process?
	private var closed = false
	private var everConnected = false
	private var ended = false
	private var desired: [URL: [Breakpoint]] = [:]
	private var stopsOnExceptions: Bool
	private var nextReference = 1
	private var references: [Int: Reference] = [:]
	private(set) var boundPort = 0

	private enum Reference {
		case property(name: String, context: Int, depth: Int)
		case context(id: Int, depth: Int)
	}

	/// `port` 0 takes a free one (a started program is told which).
	public init(port: UInt16, mappings: [PathMapping], stopsOnExceptions: Bool = false, launch: (@Sendable (Int) -> Launch)? = nil,
	            onEvent: @escaping @Sendable (DebugEvent) -> Void) {
		self.port = port
		self.mappings = mappings
		self.stopsOnExceptions = stopsOnExceptions
		self.launch = launch
		self.onEvent = onEvent
	}

	public var listeningPort: Int { lock.withLock { boundPort } }

	// MARK: Start

	/// Starts listening (and the program). Returns before anything connected.
	public func start(breakpoints: [URL: [Breakpoint]]) async throws {
		lock.withLock { desired = breakpoints }
		guard let (descriptor, bound) = Self.listen(port: port) else {
			throw Failure(message: port == 0 ? String(cString: strerror(errno)) : Strings.debug.portBusy(port: port))
		}
		lock.withLock {
			listener = descriptor
			boundPort = Int(bound)
		}
		let thread = Thread { [self] in acceptLoop(descriptor) }
		thread.name = "Xdebug listener"
		thread.start()
		if let launch {
			try run(launch(Int(bound)))
			// Xdebug is slow to start only when it is missing: say so once.
			DispatchQueue.global().asyncAfter(deadline: .now() + 10) { [weak self] in self?.hintIfSilent() }
		} else {
			onEvent(.waiting(port: Int(bound)))
		}
	}

	private func run(_ launch: Launch) throws {
		let process = Process()
		process.executableURL = URL(fileURLWithPath: launch.executable)
		process.arguments = launch.arguments
		process.currentDirectoryURL = launch.directory
		process.environment = launch.environment
		let output = Pipe()
		process.standardOutput = output
		process.standardError = output
		process.standardInput = FileHandle.nullDevice
		output.fileHandleForReading.readabilityHandler = { [weak self] handle in
			let data = handle.availableData
			if data.isEmpty { return handle.readabilityHandler = nil }
			self?.onEvent(.output(String(decoding: data, as: UTF8.self)))
		}
		process.terminationHandler = { [weak self] finished in
			// What the program wrote last is delivered first.
			output.fileHandleForReading.readabilityHandler = nil
			if let rest = try? output.fileHandleForReading.readToEnd(), !rest.isEmpty {
				self?.onEvent(.output(String(decoding: rest, as: UTF8.self)))
			}
			self?.processEnded(Int(finished.terminationStatus))
		}
		do { try process.run() } catch { throw Failure(message: error.localizedDescription) }
		let stopped = lock.withLock {
			self.process = process
			return closed
		}
		// Stopped while the program was starting: nobody else would end it.
		if stopped { process.terminate() }
	}

	private func processEnded(_ code: Int) {
		let silent = lock.withLock { !everConnected && !closed }
		if silent { onEvent(.output(Strings.debug.xdebugSilent + "\n")) }
		finishLaunched(code)
	}

	private func hintIfSilent() {
		let silent = lock.withLock { !everConnected && !closed && process?.isRunning == true }
		if silent { onEvent(.output(Strings.debug.xdebugSilent + "\n")) }
	}

	/// A launched program is the end of the session. A listening session waits for the next script.
	private func finishLaunched(_ code: Int?) {
		guard launch != nil else { return }
		end(code)
	}

	private func end(_ code: Int?) {
		let first = lock.withLock {
			defer { ended = true }
			return !ended && !closed
		}
		guard first else { return }
		close()
		onEvent(.ended(exitCode: code))
	}

	// MARK: Accepting

	static func listen(port: UInt16) -> (Int32, UInt16)? {
		let descriptor = socket(AF_INET, SOCK_STREAM, 0)
		guard descriptor >= 0 else { return nil }
		_ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
		var reuse: Int32 = 1
		setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
		var address = sockaddr_in()
		address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
		address.sin_family = sa_family_t(AF_INET)
		address.sin_port = port.bigEndian
		address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian // loopback only
		let bound = withUnsafePointer(to: &address) {
			$0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
		}
		guard bound == 0, Darwin.listen(descriptor, 4) == 0 else {
			Darwin.close(descriptor)
			return nil
		}
		var actual = sockaddr_in()
		var length = socklen_t(MemoryLayout<sockaddr_in>.size)
		_ = withUnsafeMutablePointer(to: &actual) {
			$0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
		}
		return (descriptor, UInt16(bigEndian: actual.sin_port))
	}

	private func acceptLoop(_ descriptor: Int32) {
		while true {
			var poll = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
			let ready = Darwin.poll(&poll, 1, 200)
			if lock.withLock({ closed }) { return }
			guard ready > 0 else { continue }
			let client = accept(descriptor, nil, nil)
			guard client >= 0 else { continue }
			_ = fcntl(client, F_SETFD, FD_CLOEXEC)
			let taken = lock.withLock { () -> Connection? in
				guard connection == nil, !closed else { return nil }
				let new = Connection(descriptor: client, session: self)
				connection = new
				everConnected = true
				return new
			}
			// One at a time: a second script (or request) has to wait for its turn.
			if let taken { taken.begin() } else { Darwin.close(client) }
		}
	}

	// MARK: Connection events

	fileprivate func connectionReady(_ connection: Connection, file: String?) {
		onEvent(.connected)
		Task {
			do {
				try await configure(connection)
			} catch {
				guard lock.withLock({ self.connection === connection }) else { return }
				onEvent(.output("Xdebug: \(describe(error))\n"))
			}
		}
	}

	private func configure(_ connection: Connection) async throws {
		for (name, value) in [("max_depth", "1"), ("max_children", "100"), ("max_data", "1024"), ("resolved_breakpoints", "1")] {
			// A feature the Xdebug version lacks is no reason to stop.
			_ = try? await connection.send("feature_set", [("n", name), ("v", value)])
		}
		let (all, exceptions) = lock.withLock { (desired, stopsOnExceptions) }
		for (file, list) in all {
			let rejected = try await apply(list, to: file, on: connection)
			for item in rejected { onEvent(.output(Strings.debug.breakpointRejected(file: file.lastPathComponent, line: item.line, message: item.message) + "\n")) }
		}
		if exceptions, let message = try await applyExceptions(true, on: connection) {
			onEvent(.output(Strings.debug.exceptionsRejected(message: message) + "\n"))
		}
		try await execute("run", on: connection)
	}

	fileprivate func connectionClosed(_ connection: Connection) {
		let current = lock.withLock { () -> Bool in
			guard self.connection === connection else { return false }
			self.connection = nil
			references = [:]
			return true
		}
		guard current else { return }
		if launch == nil {
			if !lock.withLock({ closed }) { onEvent(.waiting(port: listeningPort)) }
		} else {
			// The program may still run (it detached). Its end ends the session.
			DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self] in
				guard let self, self.lock.withLock({ self.process?.isRunning != true }) else { return }
				self.end(nil)
			}
		}
	}

	// MARK: Commands

	private func describe(_ error: Error) -> String {
		(error as? DBGp.Failure)?.message ?? (error as? Failure)?.message ?? error.localizedDescription
	}

	private var active: Connection? { lock.withLock { connection } }

	private func requireConnection() throws -> Connection {
		guard let connection = active else { throw Failure(message: Strings.debug.noProgram) }
		return connection
	}

	/// Sends a command that runs the program and reports the stop that answers it as an event.
	private func execute(_ command: String, on connection: Connection) async throws {
		lock.withLock { references = [:] }
		var response = try await connection.send(command, [])
		// A breakpoint that only logs lets the program go on. While stepping it stops like any other.
		while command == "run", response["status"] == "break", let (breakpoint, place) = logged(response) {
			let text = try await message(breakpoint.log, on: connection)
			onEvent(.output(place + "  " + text + "\n"))
			guard lock.withLock({ self.connection === connection }) else { return }
			response = try await connection.send(command, [])
		}
		handle(response, on: connection)
	}

	/// The logging breakpoint the program stands at, with its place to show. Xdebug may move one to the
	/// next line with code.
	private func logged(_ response: DBGp.Node) -> (Breakpoint, place: String)? {
		guard let message = response.child(named: "xdebug:message") ?? response.child(named: "message"), message["exception"] == nil,
		      let line = message["lineno"].flatMap({ Int($0) }), let path = message["filename"].flatMap(DBGp.path(ofFileURI:)) else { return nil }
		let file = URL(fileURLWithPath: PathMapping.local(path, mappings)).resolvingSymlinksInPath()
		let list = lock.withLock { desired.filter { $0.key.resolvingSymlinksInPath() == file }.flatMap(\.value) }
		guard let nearest = list.min(by: { abs($0.line - line) < abs($1.line - line) }), !nearest.log.isEmpty, abs(nearest.line - line) <= 5 else { return nil }
		return (nearest, file.lastPathComponent + ":\(line)")
	}

	/// The text with the values of the expressions in braces.
	private func message(_ text: String, on connection: Connection) async throws -> String {
		var result = ""
		for part in LogMessage.parts(of: text) {
			switch part {
			case .text(let text): result += text
			case .expression(let expression):
				let response = try await connection.send("eval", [], data: expression)
				if let failure = DBGp.failure(in: response) {
					result += "<" + failure.message + ">"
				} else {
					result += response.child(named: "property").map { DBGp.shown(DBGp.property($0)) } ?? ""
				}
			}
		}
		return result
	}

	private func handle(_ response: DBGp.Node, on connection: Connection) {
		let status = response["status"] ?? ""
		switch status {
		case "break":
			let message = response.child(named: "xdebug:message") ?? response.child(named: "message")
			let exception = message?["exception"]
			let text = message?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
			let reason = exception != nil ? "exception" : (response["reason"] ?? "ok")
			let detail = exception.map { text.isEmpty ? $0 : $0 + ": " + text }
			onEvent(.stopped(thread: 1, reason: reason, message: detail))
		case "stopping", "stopped":
			// The script is done. `stop` lets Xdebug close the connection.
			// Xdebug closes the connection itself after it; closing here is for one that does not.
			if status == "stopping" { connection.sendQuietly("stop") }
			DispatchQueue.global().asyncAfter(deadline: .now() + (status == "stopping" ? 0.3 : 0)) { connection.close() }
		default:
			// "running" or "starting" after a command: the program goes on and the next answer comes later.
			break
		}
	}

	public func step(_ step: DebugStep, thread: Int) async throws {
		let connection = try requireConnection()
		let name = switch step {
		case .resume: "run"
		case .over: "step_over"
		case .into: "step_into"
		case .out: "step_out"
		}
		// The answer comes when the program stops again, which can be long.
		Task { [self] in
			do { try await execute(name, on: connection) } catch {
				guard lock.withLock({ self.connection === connection }) else { return }
				onEvent(.output("Xdebug: \(describe(error))\n"))
			}
		}
	}

	public func pause(thread: Int) async throws {
		throw Failure(message: Strings.debug.cannotPause)
	}

	public func stack(thread: Int) async throws -> [DebugFrame] {
		let response = try await requireConnection().send("stack_get", [])
		return response.children(named: "stack").map { node in
			let file = DBGp.path(ofFileURI: node["filename"] ?? "").map { PathMapping.local($0, mappings) }
			let function = node["where"] ?? ""
			return DebugFrame(id: Int(node["level"] ?? "") ?? 0, function: function.isEmpty ? "{main}" : function,
			                  file: file.map { URL(fileURLWithPath: $0) }, line: Int(node["lineno"] ?? "") ?? 0)
		}
	}

	public func variables(frame: Int) async throws -> [DebugVariable] {
		var list = try await contextVariables(0, depth: frame)
		for (id, name) in [(1, "Superglobals"), (2, "Constants")] {
			list.append(DebugVariable(name: name, value: "", reference: makeReference(.context(id: id, depth: frame))))
		}
		return list
	}

	public func variables(reference: Int) async throws -> [DebugVariable] {
		guard let found = lock.withLock({ references[reference] }) else { return [] }
		switch found {
		case .context(let id, let depth): return try await contextVariables(id, depth: depth)
		case .property(let name, let context, let depth):
			let response = try await requireConnection().send("property_get", [("n", name), ("d", String(depth)), ("c", String(context))])
			if let failure = DBGp.failure(in: response) { throw failure }
			guard let node = response.child(named: "property") else { return [] }
			let property = DBGp.property(node)
			var list = property.children.map { variable($0, context: context, depth: depth) }
			if property.childCount > property.children.count {
				list.append(DebugVariable(name: "…", value: "\(property.childCount - property.children.count) more", reference: 0))
			}
			return list
		}
	}

	private func contextVariables(_ context: Int, depth: Int) async throws -> [DebugVariable] {
		let response = try await requireConnection().send("context_get", [("c", String(context)), ("d", String(depth))])
		if let failure = DBGp.failure(in: response) { throw failure }
		return response.children(named: "property").map { variable(DBGp.property($0), context: context, depth: depth) }
	}

	private func variable(_ property: DBGp.Property, context: Int, depth: Int) -> DebugVariable {
		let reference = property.childCount > 0
			? makeReference(.property(name: property.fullName, context: context, depth: depth)) : 0
		// Constants stay as they are, and `$this` is refused by PHP.
		let target = context == 2 || property.fullName == "$this" || !property.fullName.hasPrefix("$") ? nil
			: DebugValueTarget(name: property.fullName, context: context, frame: depth, literal: DBGp.literal(property))
		return DebugVariable(name: property.name, value: DBGp.shown(property), reference: reference, target: target)
	}

	/// Xdebug runs `name = value` in the frame: `value` is a PHP expression.
	public func setValue(_ value: String, of target: DebugValueTarget) async throws {
		let response = try await requireConnection().send("property_set", [("n", target.name), ("d", String(target.frame)), ("c", String(target.context))],
		                                                  data: value)
		if let failure = DBGp.failure(in: response) { throw failure }
		// A syntax error, a wrong type or a readonly property: Xdebug says no more than this.
		guard response["success"] == "1" else { throw Failure(message: Strings.debug.valueRefused) }
	}

	private func makeReference(_ reference: Reference) -> Int {
		lock.withLock {
			defer { nextReference += 1 }
			references[nextReference] = reference
			return nextReference
		}
	}

	public func evaluate(_ expression: String, frame: Int) async throws -> DebugVariable {
		let connection = try requireConnection()
		// `eval` always runs in the top frame. Another frame answers for variables and their parts only,
		// the way `property_get` reads them there.
		let response = frame > 0
			? try await connection.send("property_get", [("n", expression), ("d", String(frame)), ("c", "0")])
			: try await connection.send("eval", [], data: expression)
		if let failure = DBGp.failure(in: response) { throw failure }
		guard let node = response.child(named: "property") else { return DebugVariable(name: expression, value: "", reference: 0) }
		let property = DBGp.property(node)
		let reference = property.childCount > 0 ? makeReference(.property(name: property.fullName, context: 0, depth: frame)) : 0
		return DebugVariable(name: expression, value: DBGp.shown(property), reference: reference)
	}

	// MARK: Breakpoints

	public func setBreakpoints(_ file: URL, _ breakpoints: [Breakpoint]) async throws -> [DebugRejected] {
		lock.withLock { desired[file] = breakpoints }
		// Before a program connects the list is sent with the rest.
		guard let connection = active, connection.isConfigured else { return [] }
		return try await apply(breakpoints, to: file, on: connection)
	}

	private func apply(_ list: [Breakpoint], to file: URL, on connection: Connection) async throws -> [DebugRejected] {
		let remote = DBGp.fileURI(for: PathMapping.remote(file.resolvingSymlinksInPath().path, mappings))
		var rejected: [DebugRejected] = []
		// Xdebug has no "replace": the old ones go, the new ones come.
		for id in connection.takeBreakpoints(of: remote) { _ = try? await connection.send("breakpoint_remove", [("d", id)]) }
		var ids: [String] = []
		for breakpoint in list {
			let response = try await connection.send("breakpoint_set", [("t", "line"), ("f", remote), ("n", String(breakpoint.line))],
			                                         data: breakpoint.condition.isEmpty ? nil : breakpoint.condition)
			if let failure = DBGp.failure(in: response) {
				rejected.append(DebugRejected(line: breakpoint.line, message: failure.message))
			} else if let id = response["id"] {
				ids.append(id)
			}
		}
		connection.remember(ids, of: remote)
		return rejected
	}

	/// Stops where an exception or an error is thrown, a caught one too.
	public func setStopsOnExceptions(_ stops: Bool) async throws {
		lock.withLock { stopsOnExceptions = stops }
		guard let connection = active, connection.isConfigured else { return }
		if let message = try await applyExceptions(stops, on: connection) { throw Failure(message: message) }
	}

	/// The reason of a refusal, nil when it worked.
	private func applyExceptions(_ stops: Bool, on connection: Connection) async throws -> String? {
		// No file is called this.
		let key = "exceptions"
		for id in connection.takeBreakpoints(of: key) { _ = try? await connection.send("breakpoint_remove", [("d", id)]) }
		guard stops else { return nil }
		var ids: [String] = []
		defer { connection.remember(ids, of: key) }
		// Every throwable extends one of them. The wildcard `*` would stop at warnings and notices too.
		for name in ["Exception", "Error"] {
			let response = try await connection.send("breakpoint_set", [("t", "exception"), ("x", name)])
			if let failure = DBGp.failure(in: response) { return failure.message }
			if let id = response["id"] { ids.append(id) }
		}
		return nil
	}

	// MARK: Ending

	public func stop() {
		let connection = lock.withLock { self.connection }
		connection?.sendQuietly("stop")
		close()
	}

	public func terminate() { stop() }

	private func close() {
		let (descriptor, connection, process) = lock.withLock { () -> (Int32, Connection?, Process?) in
			defer { closed = true }
			let taken = (listener, self.connection, self.process)
			listener = -1
			self.connection = nil
			return taken
		}
		connection?.close()
		if descriptor >= 0 { Darwin.close(descriptor) }
		if process?.isRunning == true { process?.terminate() }
	}

	// MARK: Connection

	/// The socket of one program: reads packets, matches answers to the commands waiting for them.
	fileprivate final class Connection: @unchecked Sendable {
		private let socket: StreamSocket
		private weak var session: XdebugSession?
		private let lock = NSLock()
		private var waiting: [Int: CheckedContinuation<DBGp.Node, Error>] = [:]
		private var counter = 0
		private var open = true
		private var ready = false
		private var breakpointIDs: [String: [String]] = [:]

		init(descriptor: Int32, session: XdebugSession) {
			socket = StreamSocket(descriptor)
			self.session = session
		}

		var isConfigured: Bool { lock.withLock { ready } }

		func begin() {
			let thread = Thread { [self] in read() }
			thread.name = "Xdebug connection"
			thread.start()
		}

		func takeBreakpoints(of file: String) -> [String] {
			lock.withLock { breakpointIDs.removeValue(forKey: file) ?? [] }
		}

		func remember(_ ids: [String], of file: String) { lock.withLock { breakpointIDs[file] = ids } }

		private func read() {
			var buffer = Data()
			var initialized = false
			socket.read { data in
				buffer.append(data)
				guard let packets = DBGp.packets(from: &buffer) else { return false }
				for packet in packets {
					guard let node = DBGp.parse(packet) else { continue }
					if !initialized, node.name == "init" {
						initialized = true
						lock.withLock { ready = true }
						session?.connectionReady(self, file: node["fileuri"])
					} else if let id = Int(node["transaction_id"] ?? "") {
						let continuation = lock.withLock { waiting.removeValue(forKey: id) }
						continuation?.resume(returning: node)
					}
				}
				return true
			}
			failWaiting()
			session?.connectionClosed(self)
		}

		func send(_ name: String, _ arguments: [(String, String)], data: String? = nil) async throws -> DBGp.Node {
			try await withCheckedThrowingContinuation { continuation in
				let id: Int? = lock.withLock {
					guard open else { return nil }
					counter += 1
					waiting[counter] = continuation
					return counter
				}
				guard let id else { return continuation.resume(throwing: Failure(message: Strings.debug.connectionClosed)) }
				let bytes = DBGp.command(name, id: id, arguments.map { (flag: $0.0, value: $0.1) }, data: data)
				if !socket.write(bytes) {
					let lost = lock.withLock { waiting.removeValue(forKey: id) }
					lost?.resume(throwing: Failure(message: Strings.debug.connectionClosed))
				}
			}
		}

		/// For `stop` at the end: nobody waits for an answer.
		func sendQuietly(_ name: String) {
			let id = lock.withLock { () -> Int in
				counter += 1
				return counter
			}
			_ = socket.write(DBGp.command(name, id: id))
		}

		func close() {
			lock.withLock { open = false }
			// Ends the blocked read, which then cleans up.
			socket.shut()
		}

		private func failWaiting() {
			let pending = lock.withLock { () -> [CheckedContinuation<DBGp.Node, Error>] in
				open = false
				defer { waiting = [:] }
				return Array(waiting.values)
			}
			for continuation in pending { continuation.resume(throwing: Failure(message: Strings.debug.connectionClosed)) }
		}
	}
}

extension DBGp.Failure: LocalizedError {
	public var errorDescription: String? { message }
}
