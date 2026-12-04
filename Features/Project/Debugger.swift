import AppKit

/// The debugging of a project's Go code: its breakpoints and at most one Delve session.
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
	private let watchStore: WatchStore
	/// What the status line says about the last stop or end.
	private(set) var status = ""
	/// The panel: the state, frames or variables changed. The program or Delve wrote.
	var onChange: (() -> Void)?
	var onOutput: ((String) -> Void)?
	var onClear: (() -> Void)?

	private var session: DelveSession?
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

	/// Shows the stored breakpoints in an opened Go file and takes new ones.
	func attach(_ document: FileDocument) {
		guard !document.text.allowsBreakpoints, let url = document.url, url.pathExtension.lowercased() == "go" else { return }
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
		return breakpoints.map { Breakpoint(line: $0.line + 1, condition: $0.condition) }
	}

	// MARK: Session

	func start(_ target: DebugTarget) {
		guard project.isTrusted else { return }
		stop()
		generation += 1
		let run = generation
		state = .starting
		status = Strings.debug.starting
		changedWhileStarting = []
		endedWhileStarting = nil
		onClear?()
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
				let session = try DelveSession(delve: delve, environment: environment, target: target) { [weak owner = self] event in
					relay.add(event) { events in
						MainActor.assumeIsolated {
							for event in events { owner?.handle(event, from: relay) }
						}
					}
				}
				self.session = session
				self.relay = relay
				var breakpoints: [URL: [Breakpoint]] = [:]
				for path in store.all.keys where FileManager.default.fileExists(atPath: path) {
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
				for case .output(let text) in relay?.drain() ?? [] { write(text) }
				fail((error as? DAPError)?.message ?? error.localizedDescription)
			}
		}
	}

	func stop() {
		guard state != .idle else { return }
		finish(Strings.debug.stopped)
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
				write(((error as? DAPError)?.message ?? "") + "\n")
			}
		}
	}

	func pause() {
		guard state == .running, let session else { return }
		// Delve stops the whole program, whichever goroutine is named.
		Task { try? await session.pause(thread: 1) }
	}

	private func handle(_ event: DelveSession.Event, from source: Relay) {
		guard source === relay else { return }
		switch event {
		case .output(let text):
			write(text)
		case .stopped(let thread, let reason, let message):
			generation += 1
			state = .paused(thread: thread)
			if reason != "exception" {
				status = Strings.debug.paused
			} else if let message, DelveSession.isConditionError(message) {
				status = Strings.debug.conditionFailed(message: message)
				write(status + "\n")
			} else {
				status = Strings.debug.panicked(message: message ?? "")
			}
			clearStop()
			onChange?()
			loadStack(thread: thread)
			loadGoroutines()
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
		relay = nil
		state = .idle
		status = message
		clearStop()
		old?.stop()
		onChange?()
	}

	private func fail(_ message: String) {
		write(message.hasSuffix("\n") ? message : message + "\n")
		finish(Strings.debug.failed)
	}

	private func write(_ text: String) { onOutput?(text) }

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

	private func report(_ rejected: [DelveSession.Rejected], in file: URL) {
		for item in rejected {
			write(Strings.debug.breakpointRejected(file: file.lastPathComponent, line: item.line, message: item.message) + "\n")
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
		guard let session else { return }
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

	private func evaluateWatches() {
		guard case .paused = state, let session, frames.indices.contains(selectedFrame), !watches.isEmpty else { return }
		let frame = frames[selectedFrame].id, run = generation, index = selectedFrame, expressions = watches
		Task {
			var values: [DelveSession.Variable] = []
			for expression in expressions {
				do {
					values.append(try await session.evaluate(expression, frame: frame))
				} catch {
					let message = DelveSession.isCall(expression) ? Strings.debug.noCalls
						: (error as? DAPError)?.message ?? error.localizedDescription
					values.append(DelveSession.Variable(name: expression, value: message, reference: 0))
				}
			}
			// The list may have changed meanwhile. That change evaluates it again.
			guard run == generation, selectedFrame == index, watches == expressions else { return }
			watchValues = values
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
		let views = document.text.views
		(views.first { $0.window?.isKeyWindow == true } ?? views.first)?.reveal(line: frame.line - 1)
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
