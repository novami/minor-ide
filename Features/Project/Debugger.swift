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
	/// What the status line says about the last stop or end.
	private(set) var status = ""
	/// The panel: the state, frames or variables changed; the program or Delve wrote.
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
		observer = NotificationCenter.default.addObserver(forName: FileDocument.didSave, object: nil, queue: .main) { [weak self] note in
			guard let document = note.object as? FileDocument else { return }
			MainActor.assumeIsolated {
				// Edits move breakpoints; the saved file is what they now belong to.
				if document.text.allowsBreakpoints, let url = document.url, self?.project.contains(url) == true {
					self?.store.set(document.text.breakpointLines, of: url)
				}
			}
		}
	}

	/// Shows the stored breakpoints in an opened Go file and takes new ones.
	func attach(_ document: FileDocument) {
		guard !document.text.allowsBreakpoints, let url = document.url, url.pathExtension.lowercased() == "go" else { return }
		document.text.allowsBreakpoints = true
		document.text.setBreakpoints(lines: store.lines(of: url))
		document.text.onBreakpointToggle = { [weak self, weak document] in
			guard let self, let document, let url = document.url else { return }
			store.set(document.text.breakpointLines, of: url)
			send(url)
		}
	}

	private func lines(of url: URL) -> [Int] {
		let open = FileDocument.document(for: url)?.text
		let lines = open?.allowsBreakpoints == true ? open?.breakpointLines ?? [] : store.lines(of: url)
		return lines.map { $0 + 1 }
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
		onChange?()
		Task {
			let (login, environment) = await project.toolEnvironment()
			// Stopped, restricted or closed meanwhile.
			guard run == generation, project.isTrusted else { return }
			guard let delve = DebugTarget.delve(login) else { return fail(Strings.debug.notFound) }
			do {
				let relay = Relay()
				let session = try DelveSession(delve: delve, environment: environment, target: target) { [weak self] event in
					relay.add(event) { events in
						MainActor.assumeIsolated {
							for event in events { self?.handle(event, from: relay) }
						}
					}
				}
				self.session = session
				self.relay = relay
				var breakpoints: [URL: [Int]] = [:]
				for path in store.all.keys where FileManager.default.fileExists(atPath: path) {
					let url = URL(fileURLWithPath: path)
					breakpoints[url] = lines(of: url)
				}
				let rejected = try await session.start(breakpoints: breakpoints)
				guard self.session === session else { return }
				for (file, list) in rejected { report(list, in: file) }
				// A breakpoint may have stopped the program before the answer arrived.
				if state == .starting {
					state = .running
					status = Strings.debug.running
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
		status = Strings.debug.running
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
			status = reason == "exception" ? Strings.debug.panicked(message: message ?? "") : Strings.debug.paused
			clearStop()
			onChange?()
			loadStack(thread: thread)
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
		let lines = lines(of: url), previous = sending
		sending = Task {
			await previous?.value
			guard self.session === session else { return }
			if let rejected = try? await session.setBreakpoints(url, lines: lines) { report(rejected, in: url) }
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
		variables = []
		selectedFrame = 0
		marked?.showExecution(line: nil)
		marked = nil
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
		variables = []
		show(frame)
		onChange?()
		Task {
			let found = (try? await session.variables(frame: frame.id)) ?? []
			guard run == generation, selectedFrame == index else { return }
			variables = found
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
