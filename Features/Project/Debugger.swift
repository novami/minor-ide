import AppKit

/// The debugging of a project's Go and PHP code and its scripts: its breakpoints and at most one session, Delve for Go,
/// Xdebug for PHP and a browser or Node for JavaScript, TypeScript and Vue.
@MainActor
final class Debugger {
	enum State: Equatable {
		case idle, starting, running
		case paused(thread: Int)
	}

	private unowned let project: Project
	private let store: BreakpointStore
	private(set) var state = State.idle
	private(set) var frames: [DelveSession.Frame] = []
	private(set) var selectedFrame = 0
	private(set) var variables: [DelveSession.Variable] = []
	/// Of the stopped program, and the one whose stack is shown.
	private(set) var goroutines: [DelveSession.Goroutine] = []
	/// Expressions evaluated at every stop, and their values in the selected frame.
	private(set) var watches: [String]
	private(set) var watchValues: [DelveSession.Variable]
	/// Expressions that did not run, as they might change something.
	private var refusedWatches: Set<String> = []
	private let watchStore: WatchStore
	/// What the status line says about the last stop or end.
	private(set) var status = ""
	/// The panel: the state, frames or variables changed. The program or Delve wrote.
	var onChange: (() -> Void)?
	var onOutput: ((String) -> Void)?
	var onClear: (() -> Void)?

	private var session: DebugBackend?
	/// Xdebug listens for programs that connect, which no Stop of a script ends.
	private(set) var isListening = false
	private var relay: Relay?
	/// Grows with every start, stop and resume: answers to earlier requests are dropped.
	private var generation = 0
	/// Files whose breakpoints changed while the program was being built.
	private var changedWhileStarting: Set<URL> = []
	/// The program ended before its start was answered.
	private var endedWhileStarting: Int??
	/// Keeps breakpoint changes in the order made.
	private var sending: Task<Void, Never>?
	private weak var marked: TextDocument?
	private var observer: (any NSObjectProtocol)?

	init(project: Project) {
		self.project = project
		store = BreakpointStore(project: project.url)
		watchStore = WatchStore(project: project.url)
		watches = watchStore.all
		watchValues = watchStore.all.map { DelveSession.Variable(name: $0, value: "", reference: 0) }
		observer = NotificationCenter.default.addObserver(forName: FileDocument.didSave, object: nil, queue: .main) { [weak self] note in
			guard let document = note.object as? FileDocument else { return }
			MainActor.assumeIsolated {
				// Edits move breakpoints. The saved file is what they now belong to.
				if document.text.allowsBreakpoints, let url = document.url, self?.project.contains(url) == true {
					self?.store.set(document.text.breakpoints, of: url)
				}
			}
		}
	}

	/// Shows the stored breakpoints in an opened file and takes new ones.
	func attach(_ document: FileDocument) {
		guard !document.text.allowsBreakpoints, let url = document.url,
		      ["go", "php"].contains(url.pathExtension.lowercased()) || WebSources.extensions.contains(url.pathExtension.lowercased()) else { return }
		document.text.allowsBreakpoints = true
		document.text.setBreakpoints(store.breakpoints(of: url))
		document.text.onBreakpointChange = { [weak self, weak document] in
			guard let self, let document, let url = document.url else { return }
			store.set(document.text.breakpoints, of: url)
			send(url)
		}
	}

	/// As Delve counts the lines.
	private func breakpoints(of url: URL) -> [Breakpoint] {
		let open = FileDocument.document(for: url)?.text
		let breakpoints = open?.allowsBreakpoints == true ? open?.breakpoints ?? [] : store.breakpoints(of: url)
		return breakpoints.map { Breakpoint(line: $0.line + 1, condition: $0.condition, log: $0.log) }
	}

	// MARK: Session

	/// `variables` are added to the environment of the program.
	func start(_ target: DebugTarget, variables: [String: String] = [:]) {
		guard project.isTrusted else { return }
		stop()
		generation += 1
		let run = generation
		state = .starting
		status = Strings.debug.starting
		changedWhileStarting = []
		endedWhileStarting = nil
		clear()
		if !target.arguments.isEmpty {
			let shown = target.hidesArguments ? Strings.debug.argumentsHidden
				: DebugArguments.masked(target.arguments).joined(separator: " ")
			write(Strings.debug.startedWith(arguments: shown) + "\n")
		}
		onChange?()
		Task {
			let (login, environment) = await project.toolEnvironment()
			// Stopped, restricted or closed meanwhile.
			guard run == generation, project.isTrusted else { return }
			guard let delve = DebugTarget.delve(login) else { return fail(Strings.debug.notFound) }
			do {
				let relay = Relay()
				let session = try DelveSession(delve: delve, environment: environment.merging(variables) { $1 }, target: target) { [weak owner = self] event in
					relay.add(event) { events in
						MainActor.assumeIsolated {
							for event in events { owner?.handle(event, from: relay) }
						}
					}
				}
				self.session = session
				self.relay = relay
				var breakpoints: [URL: [Breakpoint]] = [:]
				for path in store.all.keys where path.hasSuffix(".go") && FileManager.default.fileExists(atPath: path) {
					let url = URL(fileURLWithPath: path)
					breakpoints[url] = self.breakpoints(of: url)
				}
				let rejected = try await session.start(breakpoints: breakpoints)
				guard self.session === session else { return }
				for (file, list) in rejected { report(list, in: file) }
				// A breakpoint may have stopped the program before the answer arrived.
				if state == .starting {
					state = .running
					status = Strings.common.running
				}
				for url in changedWhileStarting { send(url) }
				onChange?()
				if let code = endedWhileStarting { ended(code) }
			} catch {
				guard run == generation else { return }
				// The compiler's errors came before the refusal and still wait to be shown.
				for event in relay?.drain() ?? [] {
					if case .output(let text) = event { write(text) }
					if case .note(let text) = event { note(text) }
				}
				fail((error as? DAPError)?.message ?? error.localizedDescription)
			}
		}
	}

	func stop() {
		guard state != .idle else { return }
		finish(Strings.debug.stopped)
	}

	// MARK: PHP

	enum PHPRun {
		case file(URL, arguments: [String])
		/// Waits for Xdebug connections from anywhere (a browser request, a container).
		case listen
	}

	/// Starts an Xdebug session: the PHP file under the debugger, or only listening.
	func start(php run: PHPRun, variables: [String: String] = [:]) {
		guard project.isTrusted else { return }
		stop()
		generation += 1
		let current = generation
		state = .starting
		status = Strings.debug.starting
		changedWhileStarting = []
		endedWhileStarting = nil
		clear()
		if case .listen = run { isListening = true }
		onChange?()
		Task {
			let (login, environment) = await project.toolEnvironment()
			guard current == generation, project.isTrusted else { return }
			do {
				let (launch, mappings) = try await phpLaunch(run, login: login, environment: environment.merging(variables) { $1 },
				                                               variables: variables.keys.sorted())
				guard current == generation, project.isTrusted else { return }
				let relay = Relay()
				let port: UInt16
				if case .listen = run { port = UInt16(SettingsFile.load(SettingsFile.userURL)?.xdebugPort ?? 9003) } else { port = 0 }
				let session = XdebugSession(port: port, mappings: mappings, stopsOnExceptions: store.stopsOnExceptions, launch: launch) { [weak owner = self] event in
					relay.add(event) { events in
						MainActor.assumeIsolated {
							for event in events { owner?.handle(event, from: relay) }
						}
					}
				}
				self.session = session
				self.relay = relay
				var breakpoints: [URL: [Breakpoint]] = [:]
				for path in store.all.keys where path.hasSuffix(".php") && FileManager.default.fileExists(atPath: path) {
					let url = URL(fileURLWithPath: path)
					breakpoints[url] = self.breakpoints(of: url)
				}
				let exceptions = store.stopsOnExceptions
				try await session.start(breakpoints: breakpoints)
				guard self.session === session else { return }
				// Switched while the session was starting.
				if exceptions != store.stopsOnExceptions { sendExceptions() }
				// Listening keeps the waiting state its own event set.
				if state == .starting, !isListening {
					state = .running
					status = Strings.common.running
				}
				onChange?()
			} catch {
				guard current == generation else { return }
				fail((error as? XdebugSession.Failure)?.message ?? error.localizedDescription)
			}
		}
	}

	/// The settings that make PHP connect to the IDE without any configuration file.
	nonisolated private static func xdebugFlags(host: String, port: Int) -> [String] {
		["-dxdebug.mode=debug", "-dxdebug.start_with_request=yes", "-dxdebug.client_host=" + host, "-dxdebug.client_port=" + String(port)]
	}

	/// How PHP is started: here, or in the Compose service the project chose. Listening starts nothing.
	private func phpLaunch(_ run: PHPRun, login: LoginEnvironment, environment: [String: String], variables: [String]) async throws
		-> (launch: (@Sendable (Int) -> XdebugSession.Launch)?, mappings: [PathMapping]) {
		guard case .file(let file, let arguments) = run else { return (nil, []) }
		let root = project.url
		if project.phpService != nil {
			switch await project.phpContainer(login: login, environment: environment) {
			case .failure(let failure): throw XdebugSession.Failure(message: failure.message)
			case .success(let container):
				return ({ port in
					XdebugSession.Launch(executable: container.docker,
					                     arguments: container.arguments("php", Self.xdebugFlags(host: "host.docker.internal", port: port) + [file.path] + arguments, terminal: false,
					                                                    variables: variables),
					                     directory: root, environment: environment)
				}, container.pathMappings)
			}
		}
		guard let php = login.which("php") else { throw XdebugSession.Failure(message: Strings.debug.phpNotFound) }
		return ({ port in
			XdebugSession.Launch(executable: php, arguments: Self.xdebugFlags(host: "127.0.0.1", port: port) + [file.path] + arguments, directory: root,
			                     environment: environment)
		}, [])
	}

	// MARK: Scripts

	/// Opens the page in the browser and debugs its scripts.
	func start(_ target: BrowserTarget, in browser: BrowserTarget.Browser, arguments: [String] = []) {
		let profile = BrowserTarget.profile(for: project.url, browser: browser.id)
		startScripts(Strings.debug.browserStarting) { [self] onEvent in
			let session = await scriptSession(onEvent: onEvent)
			return (session, { breakpoints in
				try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
				try await session.start(browser: browser.program, profile: profile, address: target.address, breakpoints: breakpoints, arguments: arguments)
			})
		}
	}

	/// Debugs a script or the tests of a file by Node, here or in the container where the packages were installed.
	/// A `configuration` adds its arguments, `variables` are the values of its variables.
	func start(node request: ProjectRun.Request, configuration: RunConfiguration? = nil, variables: [String: String] = [:]) {
		let root = project.url
		startScripts(Strings.debug.nodeStarting) { [self] onEvent in
			let (login, environment) = await project.toolEnvironment()
			var command: ProjectRun.Command
			switch ProjectRun.commands(request, root: root, which: login.which) {
			case .success(let found):
				guard let first = found.first, first.needsNode else { throw ScriptSession.Failure(message: Strings.run.notRunnable) }
				command = first
			case .failure(.notFound(let tool)): throw ScriptSession.Failure(message: Strings.run.notFound(tool: tool))
			case .failure(.noTests): throw ScriptSession.Failure(message: Strings.run.noTests)
			case .failure(.notRunnable): throw ScriptSession.Failure(message: Strings.run.notRunnable)
			}
			if let configuration { command = configuration.applied(to: [command])[0] }
			let package = NodePackage(folder: command.directory)
			let found = await Task.detached(priority: .userInitiated) { package.isInstalledForLinux ? package.container(in: root, environment: environment) : nil }.value
			switch found {
			case .success(let container): command.container = container
			case .failure(let failure): throw ScriptSession.Failure(message: failure.message)
			case nil: break
			}
			guard let node = command.container == nil ? login.which("node") : "node" else { throw ScriptSession.Failure(message: Strings.run.notFound(tool: "node")) }
			guard let program = NodeProgram(command.debugging(), node: node, environment: environment.merging(variables) { $1 }) else {
				throw ScriptSession.Failure(message: Strings.debug.failed)
			}
			let session = await scriptSession(isNode: true, mappings: program.mappings, onEvent: onEvent)
			return (session, { try session.start(program, breakpoints: $0) })
		}
	}

	private func scriptSession(isNode: Bool = false, mappings: [PathMapping] = [], onEvent: @escaping @Sendable (DebugEvent) -> Void) async -> ScriptSession {
		let root = project.url
		let files = await Task.detached(priority: .userInitiated) { FileWalker.files(in: root) }.value
		return ScriptSession(root: root, files: files, isNode: isNode, mappings: mappings, stopsOnExceptions: store.stopsOnExceptions, onEvent: onEvent)
	}

	/// `prepare` makes the session for the events and says how it starts.
	private func startScripts(_ message: String, _ prepare: @escaping (_ onEvent: @escaping @Sendable (DebugEvent) -> Void) async throws
		-> (session: ScriptSession, start: ([URL: [Breakpoint]]) async throws -> Void)) {
		guard project.isTrusted else { return }
		stop()
		generation += 1
		let current = generation, root = project.url
		state = .starting
		status = message
		changedWhileStarting = []
		endedWhileStarting = nil
		clear()
		onChange?()
		Task {
			do {
				let relay = Relay()
				let (session, start) = try await prepare { [weak owner = self] event in
					relay.add(event) { events in
						MainActor.assumeIsolated {
							for event in events { owner?.handle(event, from: relay) }
						}
					}
				}
				// Stopped, restricted or closed meanwhile.
				guard current == generation, project.isTrusted else { return }
				self.session = session
				self.relay = relay
				var breakpoints: [URL: [Breakpoint]] = [:]
				for path in store.all.keys where WebSources.extensions.contains((path as NSString).pathExtension.lowercased()) && FileManager.default.fileExists(atPath: path) {
					let url = root.appendingPathComponent(String(path.dropFirst(root.standardizedFileURL.path.count + 1)))
					breakpoints[url] = self.breakpoints(of: url)
				}
				let exceptions = store.stopsOnExceptions
				try await start(breakpoints)
				guard self.session === session else { return }
				// Switched while the session was starting.
				if exceptions != store.stopsOnExceptions { sendExceptions() }
				if state == .starting {
					state = .running
					status = Strings.common.running
				}
				for url in changedWhileStarting { send(url) }
				onChange?()
				if let code = endedWhileStarting { ended(code) }
			} catch {
				guard current == generation else { return }
				fail(Self.message(of: error))
			}
		}
	}

	/// For the end of the application.
	func terminate() { session?.terminate() }

	func step(_ step: DelveSession.Step) {
		guard case .paused(let thread) = state, let session else { return }
		generation += 1
		let run = generation
		state = .running
		status = Strings.common.running
		clearStop()
		onChange?()
		Task {
			do {
				try await session.step(step, thread: thread)
			} catch {
				guard run == generation else { return }
				note((error as? DAPError)?.message ?? "")
			}
		}
	}

	/// Xdebug has no way to interrupt a running script.
	var canPause: Bool { state == .running && !(session is XdebugSession) }

	func pause() {
		guard canPause, let session else { return }
		// Delve stops the whole program, whichever goroutine is named.
		Task { try? await session.pause(thread: 1) }
	}

	private func handle(_ event: DelveSession.Event, from source: Relay) {
		guard source === relay else { return }
		switch event {
		case .output(let text):
			write(text)
		case .note(let text):
			note(text)
		case .stopped(let thread, let reason, let message):
			generation += 1
			state = .paused(thread: thread)
			if reason != "exception" {
				status = Strings.debug.paused
			} else if session is XdebugSession {
				status = Strings.debug.xdebugException(message: message ?? "")
			} else if session is ScriptSession {
				status = Strings.debug.exception(message: message ?? "")
			} else if let message, DelveSession.isConditionError(message) {
				status = Strings.debug.conditionFailed(message: message)
				note(status)
			} else {
				status = Strings.debug.panicked(message: message ?? "")
			}
			clearStop()
			onChange?()
			loadStack(thread: thread)
			if session is DelveSession { loadGoroutines() }
		case .waiting(let port):
			// Listening: no program yet, or the last one ended.
			if state != .idle {
				if case .paused = state { clearStop() }
				state = .starting
				status = Strings.debug.waitingForXdebug(port: port)
				onChange?()
			}
		case .connected:
			generation += 1
			clearStop()
			state = .running
			status = Strings.common.running
			onChange?()
		case .ended(let code):
			// After a failed start the start itself reports why.
			if state == .starting {
				endedWhileStarting = .some(code)
			} else if state != .idle {
				ended(code)
			}
		}
	}

	private func ended(_ code: Int?) {
		finish(code.map { Strings.debug.exited(status: $0) } ?? Strings.debug.ended)
	}

	private func finish(_ message: String) {
		generation += 1
		let old = session
		session = nil
		isListening = false
		relay = nil
		state = .idle
		status = message
		clearStop()
		old?.stop()
		onChange?()
	}

	private func fail(_ message: String) {
		note(message)
		finish(Strings.debug.failed)
	}

	private func write(_ text: String) {
		guard !text.isEmpty else { return }
		isLineOpen = !text.hasSuffix("\n")
		onOutput?(text)
	}

	/// Whether the program has not ended its last line.
	private var isLineOpen = false

	private func note(_ text: String) { write((isLineOpen ? "\n" : "") + text + (text.hasSuffix("\n") ? "" : "\n")) }

	private func clear() {
		isLineOpen = false
		onClear?()
	}

	private func send(_ url: URL) {
		guard let session else { return }
		guard state != .starting else {
			changedWhileStarting.insert(url)
			return
		}
		let list = breakpoints(of: url), previous = sending
		sending = Task {
			await previous?.value
			guard self.session === session else { return }
			if let rejected = try? await session.setBreakpoints(url, list) { report(rejected, in: url) }
		}
	}

	/// Whether PHP and scripts stop where an exception is thrown. A running PHP learns it at its next stop.
	var stopsOnExceptions: Bool {
		get { store.stopsOnExceptions }
		set {
			store.stopsOnExceptions = newValue
			sendExceptions()
		}
	}

	private func sendExceptions() {
		guard let session = session as? DebugValueBackend else { return }
		let stops = store.stopsOnExceptions, previous = sending
		sending = Task {
			await previous?.value
			guard self.session === session else { return }
			do { try await session.setStopsOnExceptions(stops) } catch {
				guard self.session === session else { return }
				note(Strings.debug.exceptionsRejected(message: Self.message(of: error)))
			}
		}
	}

	private static func message(of error: Error) -> String {
		(error as? XdebugSession.Failure)?.message ?? (error as? ScriptSession.Failure)?.message ?? error.localizedDescription
	}

	private func report(_ rejected: [DelveSession.Rejected], in file: URL) {
		for item in rejected {
			note(Strings.debug.breakpointRejected(file: file.lastPathComponent, line: item.line, message: item.message))
		}
	}

	// MARK: Stops

	private func clearStop() {
		frames = []
		goroutines = []
		clearValues()
		selectedFrame = 0
		marked?.showExecution(line: nil)
		marked = nil
	}

	private func clearValues() {
		variables = []
		watchValues = watches.map { DelveSession.Variable(name: $0, value: "", reference: 0) }
		refusedWatches = []
	}

	/// Shows the stack of another goroutine. Stepping then follows it.
	func select(goroutine id: Int) {
		guard case .paused(let thread) = state, id != thread else { return }
		generation += 1
		state = .paused(thread: id)
		frames = []
		selectedFrame = 0
		clearValues()
		marked?.showExecution(line: nil)
		marked = nil
		onChange?()
		loadStack(thread: id)
	}

	private func loadGoroutines() {
		guard let session = session as? DelveSession else { return }
		Task {
			let found = (try? await session.goroutines()) ?? []
			// Of this stop, whichever of its goroutines is shown by now.
			guard self.session === session, case .paused = state else { return }
			goroutines = found
			onChange?()
		}
	}

	private func loadStack(thread: Int) {
		guard let session else { return }
		let run = generation
		Task {
			let found = (try? await session.stack(thread: thread)) ?? []
			guard run == generation else { return }
			let root = DelveSession.realPath(project.url).path + "/"
			frames = found.map { frame in
				guard let path = frame.file?.path, path.hasPrefix(root) else { return frame }
				// The project's own path, which its open files have.
				return DelveSession.Frame(id: frame.id, function: frame.function,
				                          file: project.url.appendingPathComponent(String(path.dropFirst(root.count))),
				                          line: frame.line)
			}
			// A panic stands in the runtime: show the project's own code.
			select(frame: frames.firstIndex { $0.file.map(project.contains) == true } ?? 0)
			frontWindow?.showDebugger()
		}
	}

	/// Shows a frame's line and variables.
	func select(frame index: Int) {
		guard frames.indices.contains(index), let session else { return }
		selectedFrame = index
		let frame = frames[index], run = generation
		clearValues()
		show(frame)
		onChange?()
		Task {
			let found = (try? await session.variables(frame: frame.id)) ?? []
			guard run == generation, selectedFrame == index else { return }
			variables = found
			onChange?()
			evaluateWatches()
		}
	}

	/// Gives a variable of the stopped program the value of an expression. Answers with what went wrong.
	func setValue(_ value: String, of target: DebugValueTarget) async -> String? {
		guard case .paused = state, let session = session as? DebugValueBackend else { return Strings.debug.noProgram }
		let run = generation, index = selectedFrame
		do { try await session.setValue(value, of: target) } catch { return Self.message(of: error) }
		guard run == generation, selectedFrame == index, frames.indices.contains(index) else { return nil }
		let found = (try? await session.variables(frame: frames[index].id)) ?? []
		guard run == generation, selectedFrame == index else { return nil }
		variables = found
		onChange?()
		evaluateWatches()
		return nil
	}

	// MARK: Watches

	func addWatch(_ expression: String) {
		let expression = expression.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !expression.isEmpty, !watches.contains(expression) else { return }
		watches.append(expression)
		watchValues.append(DelveSession.Variable(name: expression, value: "", reference: 0))
		watchStore.set(watches)
		onChange?()
		evaluateWatches()
	}

	func removeWatch(at index: Int) {
		guard watches.indices.contains(index) else { return }
		watches.remove(at: index)
		watchValues.remove(at: index)
		watchStore.set(watches)
		onChange?()
		evaluateWatches()
	}

	func canEvaluateAnyway(at index: Int) -> Bool {
		guard case .paused = state else { return false }
		return watches.indices.contains(index) && refusedWatches.contains(watches[index])
	}

	/// Runs a watch that was refused, this once. What it changed shows in the variables and the other watches.
	func evaluateAnyway(at index: Int) {
		guard canEvaluateAnyway(at: index), let session = session as? ScriptSession, frames.indices.contains(selectedFrame) else { return }
		let expression = watches[index], frame = frames[selectedFrame].id, run = generation, selected = selectedFrame
		Task {
			let value: DelveSession.Variable
			do { value = try await session.evaluate(expression, frame: frame, mayChange: true) } catch {
				value = DelveSession.Variable(name: expression, value: Self.message(of: error), reference: 0)
			}
			let found = (try? await session.variables(frame: frame)) ?? []
			guard run == generation, selectedFrame == selected else { return }
			variables = found
			onChange?()
			evaluateWatches(keeping: value)
		}
	}

	/// `keeping` is a value that is already known.
	private func evaluateWatches(keeping known: DelveSession.Variable? = nil) {
		guard case .paused = state, let session, frames.indices.contains(selectedFrame), !watches.isEmpty else { return }
		let frame = frames[selectedFrame].id, run = generation, index = selectedFrame, expressions = watches
		Task {
			var values: [DelveSession.Variable] = [], refused: Set<String> = []
			for expression in expressions {
				if let known, known.name == expression {
					values.append(known)
					// It can run again.
					refused.insert(expression)
					continue
				}
				do {
					values.append(try await session.evaluate(expression, frame: frame))
				} catch {
					if (error as? ScriptSession.Failure)?.isRefused == true { refused.insert(expression) }
					let message = session is DelveSession && DelveSession.isCall(expression) ? Strings.debug.noCalls
						: (error as? DAPError)?.message ?? Self.message(of: error)
					values.append(DelveSession.Variable(name: expression, value: message, reference: 0))
				}
			}
			// The list may have changed meanwhile. That change evaluates it again.
			guard run == generation, selectedFrame == index, watches == expressions else { return }
			watchValues = values
			refusedWatches = refused
			onChange?()
		}
	}

	func children(of variable: DelveSession.Variable) async -> [DelveSession.Variable] {
		let run = generation
		let found = (try? await session?.variables(reference: variable.reference)) ?? []
		return run == generation ? found : []
	}

	private func show(_ frame: DelveSession.Frame) {
		marked?.showExecution(line: nil)
		marked = nil
		guard let url = frame.file, frame.line > 0, FileManager.default.fileExists(atPath: url.path),
		      let app = NSApp.delegate as? AppDelegate else { return }
		app.open(url, from: project)
		guard let document = FileDocument.document(for: url) else { return }
		document.text.showExecution(line: frame.line - 1)
		marked = document.text
		document.text.frontView?.reveal(line: frame.line - 1)
	}

	private var frontWindow: DocumentWindow? {
		NSApp.orderedWindows.lazy.compactMap { $0.delegate as? DocumentWindow }
			.first { $0.project === self.project && $0.window.isVisible }
	}

	/// Collects the events of a session so that a program writing a lot does not queue one
	/// block on the main thread per write.
	nonisolated private final class Relay: @unchecked Sendable {
		private let lock = NSLock()
		private var waiting: [DelveSession.Event] = []

		func drain() -> [DelveSession.Event] {
			lock.withLock {
				defer { waiting = [] }
				return waiting
			}
		}

		func add(_ event: DelveSession.Event, deliver: @escaping @Sendable ([DelveSession.Event]) -> Void) {
			let first = lock.withLock {
				let first = waiting.isEmpty
				if case .output(let new) = event, case .output(let old) = waiting.last {
					// Only the end of a flood is shown anyway.
					waiting[waiting.count - 1] = .output(old.utf8.count > 200_000 ? new : old + new)
				} else {
					waiting.append(event)
				}
				return first
			}
			guard first else { return }
			DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [self] in
				deliver(drain())
			}
		}
	}
}
