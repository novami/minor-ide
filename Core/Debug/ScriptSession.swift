import Foundation

/// Debugs scripts in a program that speaks the Chrome DevTools Protocol: a page in a browser, or a program of Node with all of its
/// processes. The browser starts with a profile of its own, so it has no access to the cookies and passwords of the user.
/// Every script waits before it runs until its breakpoints are set.
nonisolated public final class ScriptSession: DebugValueBackend, @unchecked Sendable {
	public struct Failure: Error, Equatable, Sendable {
		public let message: String
		/// The expression did not run, as it might change something.
		public var isRefused = false
	}

	/// What a script was made from, as far as the project has it.
	private struct Script {
		let address: String
		let mapAddress: String
		/// Of one that is not read yet.
		var text: String?
		/// Nil until it is needed.
		var origin: Origin?
		/// By source of the map.
		var names: [Int: ImportedNames] = [:]
	}

	private struct Origin {
		var map: SourceMap?
		/// By source of the map, 0 for the script itself without one.
		var files: [Int: URL] = [:]
	}

	private struct Stop {
		let session: String
		let frames: [JSONValue]
		let shown: [DebugFrame]
		/// A value was changed since. V8 keeps the variables as they were when it stopped.
		var isChanged = false
	}

	private struct Stepping {
		let step: DebugStep
		let file: URL?
		let line: Int
		let depth: Int
		var count = 0
	}

	/// An object of the stopped program, with the expression that reaches it, empty when none does.
	private struct Reference {
		let object: String
		let path: String
	}

	private static let debugged: Set<String> = ["page", "iframe", "worker", "node"]
	/// A line may take many steps in the code made from it.
	private static let maxSteps = 100, maxChildren = 1000
	/// In milliseconds. An expression that never ends would hold the program for good.
	private static let maxEvaluation = 5000.0

	private let sources: WebSources
	private let isNode: Bool
	private let onEvent: @Sendable (DebugEvent) -> Void
	private let lock = NSLock()
	private var connection: DevToolsConnection?
	/// The debugged pages, frames, workers and processes. A thread is the position of one.
	private var sessions: [String] = []
	/// Those that a user sees, also processes of Node.
	private var pages: Set<String> = []
	private var scripts: [String: [String: Script]] = [:]
	private var desired: [URL: [Breakpoint]] = [:]
	private var stopsOnExceptions: Bool
	private var placed: [URL: [(session: String, id: String)]] = [:]
	/// By condition.
	private var mistakes: [String: String] = [:]
	/// Told once.
	private var complaints: Set<String> = []
	private var halt: Stop?
	/// Another tab may stop meanwhile.
	private var waiting: [Stop] = []
	private var stepping: Stepping?
	private var isEnding = false, hasEnded = false
	private var references: [Int: Reference] = [:]
	private var nextReference = 1
	private var address: String?

	/// `files` are the paths of the project's files, `mappings` where a container has them.
	public init(root: URL, files: [String], isNode: Bool = false, mappings: [PathMapping] = [], stopsOnExceptions: Bool = false,
	            onEvent: @escaping @Sendable (DebugEvent) -> Void) {
		sources = WebSources(root: root, files: files, isNode: isNode, mappings: mappings)
		(self.isNode, self.stopsOnExceptions, self.onEvent) = (isNode, stopsOnExceptions, onEvent)
	}

	// MARK: Start and end

	public func start(browser: URL, profile: URL, address: String, breakpoints: [URL: [Breakpoint]], arguments: [String] = []) async throws {
		lock.withLock {
			desired = breakpoints
			self.address = address
		}
		let connection: DevToolsConnection
		do {
			connection = try DevToolsConnection(browser: browser, arguments: ["--user-data-dir=" + profile.path, "--no-first-run", "--no-default-browser-check"] + arguments + ["about:blank"]) { [weak self] in
				self?.received($0, $1, $2)
			} onClose: { [weak self] in self?.end(nil) }
		} catch { throw Failure(message: (error as? DevToolsConnection.Failure)?.message ?? error.localizedDescription) }
		guard take(connection) else { return connection.terminate() }
		do {
			// Tabs opened later come by themselves, stopped until they are told to go on.
			try await connection.request("Target.setAutoAttach", ["autoAttach": true, "waitForDebuggerOnStart": true, "flatten": true])
		} catch { throw Failure(message: Strings.debug.browserFailed) }
	}

	public func start(_ program: NodeProgram, breakpoints: [URL: [Breakpoint]]) throws {
		lock.withLock { desired = breakpoints }
		do {
			// Docker says there why it did not start the program.
			let connection = try DevToolsConnection(
				program: program.executable, arguments: program.arguments, directory: program.directory, environment: program.environment,
				onError: { [onEvent] in onEvent(.output($0)) },
				onEvent: { [weak self] in self?.received($0, $1, $2) },
				onClose: { [weak self] in self?.end(nil) }
			)
			if !take(connection) { connection.closeInput() }
		} catch { throw Failure(message: (error as? DevToolsConnection.Failure)?.message ?? error.localizedDescription) }
	}

	/// False when the session was stopped meanwhile.
	private func take(_ connection: DevToolsConnection) -> Bool {
		defer { connection.listen() }
		return lock.withLock {
			self.connection = connection
			return !isEnding
		}
	}

	private func end(_ code: Int?) {
		let isFirst = lock.withLock {
			defer { hasEnded = true }
			return !hasEnded
		}
		if isFirst { onEvent(.ended(exitCode: code)) }
	}

	public func stop() {
		let connection = lock.withLock {
			isEnding = true
			return self.connection
		}
		guard let connection else { return }
		if isNode { connection.closeInput() } else { connection.send("Browser.close") }
		DispatchQueue.global().asyncAfter(deadline: .now() + 3) { connection.terminate() }
	}

	/// The helper beside Node ends the program itself when nobody writes to it any more.
	public func terminate() {
		let connection = lock.withLock { self.connection }
		if isNode { connection?.closeInput() } else { connection?.terminate() }
	}

	private func send(_ method: String, _ parameters: JSONValue = [:], _ session: String) { lock.withLock { connection }?.send(method, parameters, session: session) }

	private func request(_ method: String, _ parameters: JSONValue = [:], _ session: String) async throws -> JSONValue {
		guard let connection = lock.withLock({ connection }) else { throw Failure(message: Strings.debug.noProgram) }
		do { return try await connection.request(method, parameters, session: session) } catch {
			let message = (error as? DevToolsConnection.Failure)?.message ?? ""
			throw Failure(message: message.contains("was terminated") ? Strings.debug.tooLong : message)
		}
	}

	// MARK: Events

	private func received(_ method: String, _ parameters: JSONValue, _ session: String) {
		switch method {
		case "Target.attachedToTarget": attached(parameters)
		case "Target.detachedFromTarget": if let gone = parameters["sessionId"]?.stringValue { detached(gone) }
		case "Runtime.executionContextsCleared": lock.withLock { forget(session) }
		case "Debugger.scriptParsed":
			guard let id = parameters["scriptId"]?.stringValue, let address = parameters["url"]?.stringValue, !address.isEmpty else { return }
			lock.withLock { scripts[session, default: [:]][id] = Script(address: address, mapAddress: parameters["sourceMapURL"]?.stringValue ?? "") }
		case "Debugger.paused": paused(parameters, session)
		case "Debugger.resumed": resumed(session)
		case "Module.loading": loading(parameters, session)
		case "Program.output": if let text = parameters["text"]?.stringValue, !text.isEmpty { onEvent(.output(text)) }
		case "Program.ended": end(parameters["code"]?.intValue)
		// Node writes both to its output.
		case "Runtime.consoleAPICalled" where isNode, "Runtime.exceptionThrown" where isNode: break
		case "Runtime.consoleAPICalled":
			let values = (parameters["args"]?.arrayValue ?? []).map { $0["type"]?.stringValue == "string" ? $0["value"]?.stringValue ?? "" : Self.text($0) }
			if !["clear", "endGroup"].contains(parameters["type"]?.stringValue) { onEvent(.output(values.joined(separator: " ") + "\n")) }
		case "Runtime.exceptionThrown": if let details = parameters["exceptionDetails"] { onEvent(.output(Self.message(of: details) + "\n")) }
		default: break
		}
	}

	private func attached(_ parameters: JSONValue) {
		guard let session = parameters["sessionId"]?.stringValue, let type = parameters["targetInfo"]?["type"]?.stringValue else { return }
		if Self.debugged.contains(type) {
			let first: String? = lock.withLock {
				sessions.append(session)
				guard type == "page" || type == "node" else { return nil }
				pages.insert(session)
				defer { address = nil }
				return address
			}
			if !isNode { send("Target.setAutoAttach", ["autoAttach": true, "waitForDebuggerOnStart": true, "flatten": true], session) }
			send("Runtime.enable", [:], session)
			send("Debugger.enable", [:], session)
			// Steps do not go into packages.
			send("Debugger.setBlackboxPatterns", ["patterns": .array(sources.skipped.map { .string($0) })], session)
			if lock.withLock({ stopsOnExceptions }) { send("Debugger.setPauseOnExceptions", ["state": "all"], session) }
			send("Debugger.setInstrumentationBreakpoint", ["instrumentation": "beforeScriptExecution"], session)
			if isNode {
				Task {
					await check(lock.withLock { desired.values.flatMap { $0 } }, session)
					send("Runtime.runIfWaitingForDebugger", [:], session)
				}
				return
			}
			send("Runtime.runIfWaitingForDebugger", [:], session)
			if let first { open(first, session) }
		} else {
			send("Runtime.runIfWaitingForDebugger", [:], session)
		}
	}

	private func open(_ address: String, _ session: String) {
		Task {
			await check(lock.withLock { desired.values.flatMap { $0 } }, session)
			let answer = try? await request("Page.navigate", ["url": .string(address)], session)
			if let problem = answer?["errorText"]?.stringValue { onEvent(.output(Strings.debug.pageFailed(address: address, message: problem) + "\n")) }
		}
	}

	/// A module of CommonJS waits until its breakpoints are set. V8 has not read it yet, so its address stands for it.
	private func loading(_ parameters: JSONValue, _ session: String) {
		guard let address = parameters["url"]?.stringValue else { return }
		let script = Script(address: address, mapAddress: parameters["sourceMapURL"]?.stringValue ?? "", text: parameters["source"]?.stringValue)
		let origin = hasBreakpoints ? origin(of: script) : Origin()
		Task {
			await place(origin, at: ["url": .string(address)], session) { Self.names(script.text ?? "", origin, $0) }
			send("Module.run", ["number": parameters["number"] ?? 0], session)
		}
	}

	private func detached(_ session: String) {
		let (wasStopped, isLast) = lock.withLock {
			forget(session)
			waiting.removeAll { $0.session == session }
			let wasPage = pages.remove(session) != nil
			defer { if halt?.session == session { halt = nil } }
			return (halt?.session == session, wasPage && pages.isEmpty)
		}
		// On a Mac a browser without windows would stay.
		if isLast, !isNode { return stop() }
		if wasStopped { goneOn() }
	}

	/// The scripts of a page that is gone, with the lock held.
	private func forget(_ session: String) {
		scripts[session] = nil
		for file in placed.keys { placed[file]?.removeAll { $0.session == session } }
	}

	/// The program runs without having been told to, as after a reload.
	private func resumed(_ session: String) {
		let isOwn = lock.withLock {
			guard halt?.session == session else { return true }
			halt = nil
			return false
		}
		if !isOwn { goneOn() }
	}

	private func goneOn() {
		onEvent(.connected)
		showNext()
	}

	private func showNext() {
		let next: Stop? = lock.withLock {
			guard halt == nil, !waiting.isEmpty else { return nil }
			let next = waiting.removeFirst()
			halt = next
			references = [:]
			return next
		}
		if let next { onEvent(.stopped(thread: thread(of: next.session), reason: "breakpoint", message: nil)) }
	}

	private func thread(of session: String) -> Int { lock.withLock { sessions.firstIndex(of: session) ?? 0 } }

	// MARK: Scripts

	/// The files behind a script. Reads its map the first time.
	private func origin(of id: String, _ session: String) -> Origin {
		guard let script = lock.withLock({ scripts[session]?[id] }) else { return Origin() }
		if let known = script.origin { return known }
		let result = origin(of: script)
		lock.withLock { scripts[session]?[id]?.origin = result }
		return result
	}

	private func origin(of script: Script) -> Origin {
		var result = Origin()
		if !sources.isForeign(script.address) {
			let own = sources.file(for: script.address)
			if let map = map(of: script, own) {
				for (at, source) in map.sources.enumerated() { result.files[at] = sources.file(for: WebSources.address(of: source, in: script.address)) }
				if !result.files.isEmpty { result.map = map }
			} else if let own, sources.isPlain(own) {
				result.files = [0: own]
			}
		}
		return result
	}

	/// The imported names of a file behind a script.
	private func names(of id: String, _ source: Int, _ session: String) async -> ImportedNames? {
		if let known = lock.withLock({ scripts[session]?[id]?.names[source] }) { return known }
		let origin = origin(of: id, session)
		guard origin.map != nil, let text = try? await request("Debugger.getScriptSource", ["scriptId": .string(id)], session)["scriptSource"]?.stringValue,
		      let found = Self.names(text, origin, source) else { return nil }
		lock.withLock { scripts[session]?[id]?.names[source] = found }
		return found
	}

	private static func names(_ script: String, _ origin: Origin, _ source: Int) -> ImportedNames? {
		guard let map = origin.map, let file = origin.files[source], let text = BoundedRead.text(file) else { return nil }
		return ImportedNames(script: script, map: map, index: source, source: text)
	}

	/// The expression as the script of a frame has it.
	private func translated(_ expression: String, _ call: JSONValue, _ session: String) async -> String {
		guard let place = call["location"], let id = place["scriptId"]?.stringValue, let line = place["lineNumber"]?.intValue,
		      let source = origin(of: id, session).map?.original(line: line, column: place["columnNumber"]?.intValue ?? 0)?.source,
		      let names = await self.names(of: id, source, session), names.applied(to: expression) != expression else { return expression }
		var nearer: Set<String> = []
		for scope in call["scopeChain"]?.arrayValue ?? [] where scope["type"]?.stringValue != "global" {
			guard let object = scope["object"]?["objectId"]?.stringValue else { continue }
			nearer.formUnion(((try? await properties(of: object, session)) ?? []).compactMap { $0["name"]?.stringValue })
		}
		return names.applied(to: expression, nearer: nearer)
	}

	private func map(of script: Script, _ file: URL?) -> SourceMap? {
		if script.mapAddress.hasPrefix("data:") { return SourceMap(dataURL: script.mapAddress) }
		// Beside the script in the project. One that only the server has is not asked for.
		guard !script.mapAddress.isEmpty, let file, let name = script.mapAddress.split(separator: "/").last?.prefix(while: { $0 != "?" }), !name.isEmpty else { return nil }
		return BoundedRead.data(file.deletingLastPathComponent().appendingPathComponent(String(name)), limit: 64 << 20).flatMap(SourceMap.init(_:))
	}

	private func address(of frame: JSONValue, _ session: String) -> String {
		frame["location"]?["scriptId"]?.stringValue.flatMap { id in lock.withLock { scripts[session]?[id]?.address } } ?? frame["url"]?.stringValue ?? ""
	}

	private func location(_ frame: JSONValue, _ session: String) -> (file: URL?, line: Int, isOwn: Bool) {
		guard let place = frame["location"], let id = place["scriptId"]?.stringValue, let line = place["lineNumber"]?.intValue else { return (nil, 0, false) }
		let origin = origin(of: id, session)
		guard let map = origin.map else { return (origin.files[0], line + 1, origin.files[0] != nil) }
		guard let found = map.original(line: line, column: place["columnNumber"]?.intValue ?? 0), let file = origin.files[found.source] else { return (nil, 0, true) }
		return (file, found.line + 1, true)
	}

	// MARK: Breakpoints

	public func setBreakpoints(_ file: URL, _ breakpoints: [Breakpoint]) async throws -> [DebugRejected] {
		if let session = lock.withLock({ halt?.session ?? sessions.last { pages.contains($0) } }) { await check(breakpoints, session) }
		let (old, loaded) = lock.withLock {
			desired[file] = breakpoints
			defer { placed[file] = nil }
			return (placed[file] ?? [], scripts.flatMap { session, all in all.keys.map { (session, $0) } })
		}
		for (session, id) in old { _ = try? await request("Debugger.removeBreakpoint", ["breakpointId": .string(id)], session) }
		for (session, id) in loaded { await place(in: id, session, only: file) }
		return []
	}

	private var hasBreakpoints: Bool { lock.withLock { desired.values.contains { !$0.isEmpty } } }

	/// Sets the breakpoints of a script.
	private func place(in id: String, _ session: String, only: URL? = nil) async {
		// Reading maps takes time.
		guard hasBreakpoints else { return }
		await place(origin(of: id, session), at: ["scriptId": .string(id)], session, only: only) { await self.names(of: id, $0, session) }
	}

	/// `script` names it by its number, or by its address when it is not read yet.
	private func place(_ origin: Origin, at script: [String: JSONValue], _ session: String, only: URL? = nil,
	                   names: (Int) async -> ImportedNames?) async {
		for (source, file) in origin.files where only == nil || only == file {
			for breakpoint in lock.withLock({ desired[file] }) ?? [] {
				let condition = Self.condition(of: breakpoint)
				if let problem = lock.withLock({ mistakes[condition] }) {
					complain(file, breakpoint.line, problem)
					continue
				}
				guard let place = origin.map.map({ $0.generated(source: source, line: breakpoint.line - 1) }) ?? (breakpoint.line - 1, 0) else {
					complain(file, breakpoint.line, Strings.debug.noCode)
					continue
				}
				let running = condition.isEmpty ? "" : await names(source)?.applied(to: condition) ?? condition
				let isRead = script["scriptId"] != nil
				let location = script.merging(["lineNumber": .number(Double(place.line)), "columnNumber": .number(Double(place.column))]) { $1 }
				let parameters = (isRead ? ["location": .object(location)] : location).merging(["condition": .string(running)]) { $1 }
				// Fails when another one is there, or when the page is gone.
				guard let answer = try? await request(isRead ? "Debugger.setBreakpoint" : "Debugger.setBreakpointByUrl", .object(parameters), session),
				      let id = answer["breakpointId"]?.stringValue else { continue }
				lock.withLock { placed[file, default: []].append((session, id)) }
			}
		}
	}

	/// Every one that goes through the code of the project, wherever it was thrown: runners of tests catch them all.
	public func setStopsOnExceptions(_ stops: Bool) async throws {
		let current = lock.withLock {
			stopsOnExceptions = stops
			return sessions
		}
		// Fails where the page or process is gone.
		for session in current { _ = try? await request("Debugger.setPauseOnExceptions", ["state": stops ? "all" : "none"], session) }
	}

	private func complain(_ file: URL, _ line: Int, _ message: String) {
		let isNew = lock.withLock { complaints.insert("\(file.path):\(line):\(message)").inserted }
		if isNew { onEvent(.output(Strings.debug.breakpointRejected(file: file.lastPathComponent, line: line, message: message) + "\n")) }
	}

	/// The expression that decides, empty without one.
	private static func condition(of breakpoint: Breakpoint) -> String {
		guard !breakpoint.log.isEmpty else { return breakpoint.condition }
		let parts = LogMessage.parts(of: breakpoint.log).map { part in
			switch part {
			case .text(let text): quoted(text)
			case .expression(let code): "((value) => typeof value === 'object' && value !== null ? JSON.stringify(value) : String(value))(\(code)\n)"
			}
		}
		let log = "(console.log([\(parts.joined(separator: ", "))].join('')), false)"
		return breakpoint.condition.isEmpty ? log : "(\(breakpoint.condition)\n) && \(log)"
	}

	/// Finds mistakes in conditions, which the browser would take as false without a word. Never where a script waits to run:
	/// compiling would wait with it, and evaluating ends the page.
	private func check(_ breakpoints: [Breakpoint], _ session: String) async {
		for condition in Set(breakpoints.map(Self.condition)) where !condition.isEmpty {
			let call = lock.withLock { halt?.session == session ? halt?.frames.first?["callFrameId"]?.stringValue : nil }
			let compiled = if let call {
				// Makes a function that does not run.
				try? await request("Debugger.evaluateOnCallFrame", ["callFrameId": .string(call), "expression": .string("() => (\(condition)\n)"), "silent": true], session)
			} else {
				try? await request("Runtime.compileScript", ["expression": .string("(\(condition)\n)"), "sourceURL": "", "persistScript": false], session)
			}
			let problem = compiled?["exceptionDetails"].map(Self.message(of:))
			lock.withLock { mistakes[condition] = problem }
		}
	}

	private static func quoted(_ text: String) -> String {
		(try? JSONEncoder().encode(text)).map { String(decoding: $0, as: UTF8.self) } ?? "''"
	}

	// MARK: Stops

	private func paused(_ parameters: JSONValue, _ session: String) {
		let reason = parameters["reason"]?.stringValue ?? "", id = parameters["data"]?["scriptId"]?.stringValue
		if reason == "instrumentation" {
			Task {
				if let id { await place(in: id, session) }
				send("Debugger.resume", [:], session)
			}
			return
		}
		let frames = (parameters["callFrames"]?.arrayValue ?? []).filter { !sources.isHelper(address(of: $0, session)) }
		var isOwn = false
		let shown = frames.enumerated().map { at, frame in
			let place = location(frame, session)
			if at == 0 { isOwn = place.isOwn }
			let name = frame["functionName"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "(anonymous)"
			let end = address(of: frame, session).prefix { $0 != "?" }.split(separator: "/").last.map { " (\($0))" } ?? ""
			return DebugFrame(id: at, function: place.file == nil ? name + end : name, file: place.file, line: place.line)
		}
		let hasHit = parameters["hitBreakpoints"]?.arrayValue?.isEmpty == false
		let isException = reason == "exception" || reason == "promiseRejection"
		if isException, !hasHit {
			// Packages catch many of their own.
			if !shown.contains(where: { $0.file != nil }) { return send(nextStep(shown, isOwn: isOwn) ?? "Debugger.resume", [:], session) }
		} else if !hasHit, let next = nextStep(shown, isOwn: isOwn) {
			return send(next, [:], session)
		}
		let stop = Stop(session: session, frames: frames, shown: shown)
		let isShown: Bool = lock.withLock {
			stepping = nil
			if self.halt != nil {
				waiting.append(stop)
				return false
			}
			self.halt = stop
			references = [:]
			return true
		}
		guard isShown else { return }
		onEvent(.stopped(thread: thread(of: session), reason: isException ? "exception" : "breakpoint",
		                 message: isException ? parameters["data"].map { Self.message(of: ["exception": $0]) } : nil))
	}

	/// Goes on where a step ended on the same line of the source, or in code that is not the project's.
	private func nextStep(_ frames: [DebugFrame], isOwn: Bool) -> String? {
		lock.withLock {
			guard var step = stepping, let top = frames.first, step.count < Self.maxSteps else { return nil }
			step.count += 1
			stepping = step
			let again = step.step == .into ? "Debugger.stepInto" : "Debugger.stepOver"
			if top.file == nil { return isOwn ? again : frames.contains { $0.file != nil } ? "Debugger.stepOut" : "Debugger.resume" }
			return step.step != .out && top.file == step.file && top.line == step.line && frames.count == step.depth ? again : nil
		}
	}

	public func step(_ step: DebugStep, thread: Int) async throws {
		let current: Stop? = lock.withLock {
			defer { halt = nil }
			guard let stop = halt else { return nil }
			references = [:]
			stepping = step == .resume ? nil : Stepping(step: step, file: stop.shown.first?.file, line: stop.shown.first?.line ?? 0, depth: stop.shown.count)
			return stop
		}
		guard let current else { return }
		let method = switch step {
		case .resume: "Debugger.resume"
		case .over: "Debugger.stepOver"
		case .into: "Debugger.stepInto"
		case .out: "Debugger.stepOut"
		}
		do {
			_ = try await request(method, [:], current.session)
		} catch let failure as Failure where failure.message.isEmpty {
			// The program ran to its end before it could answer.
			return
		}
		if step == .resume { showNext() }
	}

	public func pause(thread: Int) async throws {
		// The tab opened last. Asking all of them would stop the others some time later.
		if let page = lock.withLock({ sessions.last { pages.contains($0) } }) { send("Debugger.pause", [:], page) }
	}

	// MARK: Values

	public func stack(thread: Int) async throws -> [DebugFrame] { lock.withLock { halt?.shown ?? [] } }

	private func current(_ frame: Int) throws -> (session: String, frame: JSONValue) {
		guard let stop = lock.withLock({ halt }), stop.frames.indices.contains(frame) else { throw Failure(message: Strings.debug.noProgram) }
		return (stop.session, stop.frames[frame])
	}

	/// What Node gives to every file, listed after its own variables.
	private static let nodeNames: Set<String> = ["exports", "require", "module", "__filename", "__dirname"]

	/// The variables of the function and those around it. What every page has is left out.
	public func variables(frame: Int) async throws -> [DebugVariable] {
		let (session, call) = try current(frame), isChanged = lock.withLock { halt?.isChanged == true }
		var result: [DebugVariable] = [], seen: Set<String> = [], fromNode: [DebugVariable] = []
		if let this = call["this"], this["type"]?.stringValue != "undefined", this["className"]?.stringValue != "Window" {
			result.append(variable("this", this, path: "this"))
		}
		for scope in call["scopeChain"]?.arrayValue ?? [] where scope["type"]?.stringValue != "global" {
			guard let object = scope["object"]?["objectId"]?.stringValue else { continue }
			let found = try await properties(of: object, session).filter { item in
				// Vite makes the first out of imports.
				guard let name = item["name"]?.stringValue, !name.hasPrefix("__vite_ssr_"), !name.hasPrefix("__vi_") else { return false }
				return item["value"] != nil && seen.insert(name).inserted
			}
			// A module has many functions, its values come first.
			func isFunction(_ item: JSONValue) -> Bool { item["value"]?["type"]?.stringValue == "function" }
			for item in found.filter({ !isFunction($0) }) + found.filter(isFunction) {
				guard let name = item["name"]?.stringValue, var value = item["value"] else { continue }
				if isChanged, let now = await self.value(of: name, call, session) { value = now }
				let shown = variable(name, value, path: name, frame: frame)
				if isNode, Self.nodeNames.contains(name) { fromNode.append(shown) } else { result.append(shown) }
			}
		}
		return result + fromNode
	}

	/// What a variable holds now, nil when it cannot be read.
	private func value(of name: String, _ call: JSONValue, _ session: String) async -> JSONValue? {
		let answer = try? await request("Debugger.evaluateOnCallFrame", ["callFrameId": call["callFrameId"] ?? "", "expression": .string(name), "throwOnSideEffect": true,
		                                                                 "generatePreview": true, "silent": true, "timeout": .number(Self.maxEvaluation)], session)
		return answer?["exceptionDetails"] == nil ? answer?["result"] : nil
	}

	private func properties(of object: String, _ session: String) async throws -> [JSONValue] {
		let answer = try await request("Runtime.getProperties", ["objectId": .string(object), "ownProperties": true, "generatePreview": true], session)
		let hidden: Set<String> = ["[[Prototype]]", "[[Handler]]", "[[IsRevoked]]", "[[Scopes]]", "[[FunctionLocation]]"]
		let inner = (answer["internalProperties"]?.arrayValue ?? []).filter { !hidden.contains($0["name"]?.stringValue ?? "") }
		return Array(((answer["result"]?.arrayValue ?? []) + inner).prefix(Self.maxChildren))
	}

	public func variables(reference: Int) async throws -> [DebugVariable] {
		guard let (session, found) = lock.withLock({ halt.flatMap { stop in references[reference].map { (stop.session, $0) } } }) else { return [] }
		return try await properties(of: found.object, session).compactMap { item in
			guard let name = item["name"]?.stringValue else { return nil }
			// Asking a getter runs code of the program.
			guard let value = item["value"] else { return DebugVariable(name: name, value: "(…)", reference: 0) }
			let isInner = name.hasPrefix("[["), isIndex = !name.isEmpty && name.utf8.allSatisfy { (48...57).contains($0) }
			let isName = name.wholeMatch(of: #/[\p{L}_$][\p{L}\p{N}_$]*/#) != nil
			let path = found.path.isEmpty || isInner || item["symbol"] != nil ? "" : isName ? found.path + "." + name : found.path + "[" + (isIndex ? name : Self.quoted(name)) + "]"
			return variable(name, value, path: path, frame: 0, isWritable: item["writable"] != .bool(false))
		}
	}

	private func variable(_ name: String, _ value: JSONValue, path: String, frame: Int = 0, isWritable: Bool = true) -> DebugVariable {
		var reference = 0
		if let object = value["objectId"]?.stringValue {
			reference = lock.withLock {
				defer { nextReference += 1 }
				references[nextReference] = Reference(object: object, path: path)
				return nextReference
			}
		}
		let isPlain = value["objectId"] == nil
		let target = path.isEmpty || path == "this" || !isWritable ? nil : DebugValueTarget(name: path, context: 0, frame: frame, literal: isPlain ? Self.text(value) : "")
		return DebugVariable(name: name, value: Self.text(value), reference: reference, target: target)
	}

	/// Only what changes nothing: the page may not notice that it is watched.
	public func evaluate(_ expression: String, frame: Int) async throws -> DebugVariable { try await evaluate(expression, frame: frame, mayChange: false) }

	/// `mayChange` runs also what V8 cannot vouch for, as reading reactive values of Vue. The user has to ask for it.
	public func evaluate(_ expression: String, frame: Int, mayChange: Bool) async throws -> DebugVariable {
		let (session, call) = try current(frame), running = await translated(expression, call, session)
		if mayChange { lock.withLock { halt?.isChanged = true } }
		let answer = try await request("Debugger.evaluateOnCallFrame", ["callFrameId": call["callFrameId"] ?? "", "expression": .string("(\(running)\n)"),
		                                                                "throwOnSideEffect": .bool(!mayChange), "generatePreview": true, "silent": true, "timeout": .number(Self.maxEvaluation)], session)
		if let problem = answer["exceptionDetails"] {
			let message = Self.message(of: problem)
			let isRefused = message.contains("Possible side-effect")
			throw Failure(message: isRefused ? Strings.debug.sideEffect : message, isRefused: isRefused)
		}
		let found = variable(expression, answer["result"] ?? .null, path: "")
		return DebugVariable(name: expression, value: found.value, reference: found.reference)
	}

	public func setValue(_ value: String, of target: DebugValueTarget) async throws {
		let (session, call) = try current(target.frame), value = await translated(value, call, session)
		let answer = try await request("Debugger.evaluateOnCallFrame", ["callFrameId": call["callFrameId"] ?? "", "expression": .string("\(target.name) = (\(value)\n)"), "silent": true, "timeout": .number(Self.maxEvaluation)], session)
		if let problem = answer["exceptionDetails"] { throw Failure(message: Self.message(of: problem)) }
		lock.withLock { halt?.isChanged = true }
	}

	/// The first line of an error.
	private static func message(of details: JSONValue) -> String {
		let text = details["exception"]?["description"]?.stringValue ?? details["exception"].map { Self.text($0) } ?? details["text"]?.stringValue ?? ""
		return text.split(separator: "\n").first.map(String.init) ?? ""
	}

	/// A value on one line, objects with their first properties.
	static func text(_ value: JSONValue) -> String {
		if let special = value["unserializableValue"]?.stringValue { return special }
		switch value["type"]?.stringValue {
		case "undefined": return "undefined"
		case "string": return quoted(value["value"]?.stringValue ?? "").replacing("\\/", with: "/")
		case "function": return "ƒ " + (value["description"]?.stringValue ?? "").prefix { $0 != "{" && $0 != "\n" }.trimmingCharacters(in: .whitespaces)
		case "object":
			if value["subtype"]?.stringValue == "null" { return "null" }
			let name = value["description"]?.stringValue ?? "Object"
			guard let preview = value["preview"], !["error", "date", "regexp", "node"].contains(value["subtype"]?.stringValue) else { return name }
			return shown(preview, name)
		default: return value["description"]?.stringValue ?? {
			switch value["value"] {
			case .bool(let bool): bool ? "true" : "false"
			case .number(let number): String(number)
			default: ""
			}
		}()
		}
	}

	private static func shown(_ preview: JSONValue, _ name: String) -> String {
		func short(_ item: JSONValue) -> String {
			let text = item["value"]?.stringValue ?? ""
			return item["type"]?.stringValue == "string" ? "\"\(text)\"" : text.isEmpty ? "…" : text
		}
		let isArray = preview["subtype"]?.stringValue == "array"
		var parts = (preview["properties"]?.arrayValue ?? []).map { item in
			isArray ? short(item) : (item["name"]?.stringValue ?? "") + ": " + short(item)
		}
		parts += (preview["entries"]?.arrayValue ?? []).map { entry in (entry["key"].map { ($0["description"]?.stringValue ?? "") + " => " } ?? "") + (entry["value"]?["description"]?.stringValue ?? "") }
		if preview["overflow"] == .bool(true) { parts.append("…") }
		let inside = parts.joined(separator: ", ")
		return isArray ? "[\(inside)]" : (name == "Object" ? "" : name + " ") + "{\(inside)}"
	}
}
