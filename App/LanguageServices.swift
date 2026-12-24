import AppKit

/// gopls of one project. It starts when the first Go file of
/// a trusted project is shown in an editor and runs until the project closes or is restricted.
/// Shown files are opened in the server, edits and saves follow them, FSEvents become watched
/// file changes. Status and progress go to the status bars, the log to the Language Servers panel.
@MainActor
final class LanguageServices {
	enum Status: Equatable {
		/// No server needed yet (no Go file shown, or Restricted Mode).
		case idle
		case locating
		/// gopls was not found. `goInstalled` says whether it can be installed with `go install`.
		case missing(goInstalled: Bool)
		case installing
		case server(ServerState)
	}

	private(set) weak var project: Project?
	private(set) var status: Status = .idle
	private(set) var progress = ProgressTracker()
	/// Log lines, oldest first, at most `logLimit`.
	private(set) var log: [String] = []
	static let logLimit = 5000
	/// Called when the status or progress changes (status bars, panel).
	var onUpdate: [() -> Void] = []
	/// Called with every new log line (the panel appends it).
	var onLog: ((String) -> Void)?
	/// Diagnostics by URI as the server published them (files with none are left out).
	private(set) var problems: [String: PublishedDiagnostics] = [:]
	/// Called when diagnostics arrive or are cleared (Problems panel).
	var onProblems: [() -> Void] = []
	/// Edits of open documents by the version they made: diagnostics of an older version are
	/// moved through them to the current text.
	private var edits: [String: [(version: Int, changes: ChangeSet)]] = [:]
	static let keptEdits = 64

	private(set) var server: LanguageServer?
	private struct Opened {
		weak var doc: FileDocument?
		let uri: String
	}
	private var opened: [ObjectIdentifier: Opened] = [:]
	private var observers: [NSObjectProtocol] = []
	/// Files outside the project opened from it (a jump into the standard library): the
	/// server takes them too.
	private var adopted: Set<String> = []
	private var closed = false
	private let time: DateFormatter = {
		let f = DateFormatter()
		f.dateFormat = "HH:mm:ss"
		return f
	}()

	init(project: Project) {
		self.project = project
		let center = NotificationCenter.default
		// URL changes (Save As, rename) reopen the file under its new address.
		observers.append(center.addObserver(forName: FileDocument.stateDidChange, object: nil, queue: .main) { [weak self] _ in
			MainActor.assumeIsolated { self?.scheduleSync() }
		})
		observers.append(center.addObserver(forName: FileDocument.didSave, object: nil, queue: .main) { [weak self] note in
			guard let object = note.object else { return }
			let id = ObjectIdentifier(object as AnyObject)
			MainActor.assumeIsolated {
				guard let self else { return }
				self.sync()
				if let entry = self.opened[id] { self.server?.save(uri: entry.uri) }
				// A saved file can change what names in the other files are.
				self.refreshSemanticTokens()
			}
		})
	}

	// MARK: Documents

	private var syncPending = false

	/// Syncs once after the current event (windows and panes finish closing first).
	func scheduleSync() {
		guard !syncPending else { return }
		syncPending = true
		DispatchQueue.main.async { [weak self] in
			MainActor.assumeIsolated {
				self?.syncPending = false
				self?.sync()
			}
		}
	}

	/// Opens shown project files the server handles and closes the rest. Starts gopls when
	/// the first such file shows, stops it in Restricted Mode.
	func sync() {
		guard let project, !closed else { return }
		guard project.isTrusted else { return shutDown(log: "restricted mode") }
		let wanted = FileDocument.all.filter { doc in
			guard let url = doc.url, project.contains(url) || adopted.contains(url.standardizedFileURL.path),
			      !doc.text.views.isEmpty else { return false }
			return Gopls.languageID(forPath: url.path) != nil
		}
		for (id, entry) in opened {
			if let doc = entry.doc, wanted.contains(where: { $0 === doc }), doc.url.map(Self.uri) == entry.uri { continue }
			server?.close(uri: entry.uri)
			entry.doc?.text.onTextEdit = nil
			entry.doc?.text.setDiagnostics([])
			entry.doc?.text.showsDiagnostics = false
			entry.doc?.text.setSemanticTokens([])
			entry.doc?.text.setInlayHints([])
			semanticTasks.removeValue(forKey: entry.uri)?.cancel()
			edits[entry.uri] = nil
			opened[id] = nil
		}
		guard let server else {
			if !wanted.isEmpty { locate() }
			return
		}
		for doc in wanted where opened[ObjectIdentifier(doc)] == nil {
			guard let url = doc.url, let languageID = Gopls.languageID(forPath: url.path) else { continue }
			let uri = Self.uri(url)
			let text = doc.text
			server.open(uri: uri, languageID: languageID, version: text.version, text: text.rope)
			text.onTextEdit = { [weak server, weak self, weak doc] changes, rope, version in
				server?.change(uri: uri, version: version, changes: changes, text: rope)
				if let doc { self?.scheduleSemanticTokens(doc, uri: uri, delay: .milliseconds(300)) }
				self?.edits[uri, default: []].append((version, changes))
				if let n = self?.edits[uri]?.count, n > Self.keptEdits { self?.edits[uri]?.removeFirst(n - Self.keptEdits) }
			}
			opened[ObjectIdentifier(doc)] = Opened(doc: doc, uri: uri)
			scheduleSemanticTokens(doc, uri: uri, delay: .zero)
			text.showsDiagnostics = true
			// Problems the server found before the file was opened (positions in the text on disk).
			if let report = problems[uri] {
				let encoding = server.positionEncoding
				defer { project.golangci.show(in: doc) }
				text.setServerDiagnostics(zip(report.diagnostics, report.diagnostics.map { text.rope.range(of: $0.range, encoding: encoding) }).map(Self.diagnostic))
			}
		}
	}

	/// How the server counts characters (positions of files that are not open).
	var positionEncoding: PositionEncoding { server?.positionEncoding ?? .utf16 }

	/// Whether the server has `doc` open (its diagnostics are in its text).
	func isTracking(_ doc: FileDocument) -> Bool { opened[ObjectIdentifier(doc)]?.doc === doc }

	// MARK: Semantic tokens

	private var semanticTasks: [String: Task<Void, Never>] = [:]

	/// Asks for the document's semantic tokens after `delay`, a newer request or edit replaces
	/// a pending one, and an answer for older text is dropped.
	private func scheduleSemanticTokens(_ doc: FileDocument, uri: String, delay: Duration) {
		semanticTasks[uri]?.cancel()
		semanticTasks[uri] = Task { [weak self, weak doc] in
			if delay > .zero { try? await Task.sleep(for: delay) }
			guard !Task.isCancelled, let self, let doc, let server, let legend = server.semanticLegend,
			      opened[ObjectIdentifier(doc)]?.uri == uri else { return }
			let text = doc.text, rope = text.rope, version = text.version
			let lines = await Task.detached(priority: .userInitiated) { () -> [[Token]]? in
				guard let tokens = try? await server.semanticTokens(uri: uri, in: rope) else { return nil }
				return Self.colors(tokens, legend)
			}.value
			guard let lines, !Task.isCancelled, text.version == version, opened[ObjectIdentifier(doc)]?.uri == uri else { return }
			text.setSemanticTokens(lines)
			guard EditorView.showsInlayHints, let hints = try? await server.inlayHints(uri: uri, in: rope),
			      !Task.isCancelled, text.version == version, opened[ObjectIdentifier(doc)]?.uri == uri else { return }
			text.setInlayHints(hints)
		}
	}

	func refreshSemanticTokens() {
		for entry in opened.values {
			if let doc = entry.doc { scheduleSemanticTokens(doc, uri: entry.uri, delay: .zero) }
		}
	}

	/// Editor tokens for the server's tokens. Types the lexer colours well are left out.
	/// Only the readonly modifier changes a colour.
	nonisolated static func colors(_ lines: [[SemanticToken]], _ legend: SemanticLegend) -> [[Token]] {
		let readonly = legend.modifiers.firstIndex(of: "readonly").map { 1 << $0 } ?? 0
		let plain = legend.types.map { TokenKind(semanticType: $0, modifiers: []) }
		let fixed = legend.types.map { TokenKind(semanticType: $0, modifiers: ["readonly"]) }
		return lines.map { line in
			line.compactMap { t in
				guard t.type >= 0, t.type < plain.count, let kind = (t.modifiers & readonly != 0 ? fixed : plain)[t.type] else { return nil }
				return Token(t.start, t.length, kind)
			}
		}
	}

	// MARK: Diagnostics

	private func received(_ report: PublishedDiagnostics) {
		problems[report.uri] = report.diagnostics.isEmpty ? nil : report
		if let entry = opened.values.first(where: { $0.uri == report.uri }), let doc = entry.doc {
			// Too old to move to the current text: the server publishes again for the newer one.
			if let ranges = report.ranges, let version = report.version, let current = moved(ranges, uri: report.uri, from: version, to: doc.text.version) {
				doc.text.setServerDiagnostics(zip(report.diagnostics, current).map(Self.diagnostic))
				project?.golangci.show(in: doc)
			}
		}
		for handler in onProblems { handler() }
	}

	/// Byte ranges of `version` in the text of `current`, through the edits in between.
	private func moved(_ ranges: [Range<Int>], uri: String, from version: Int, to current: Int) -> [Range<Int>]? {
		guard version != current else { return ranges }
		let log = edits[uri] ?? []
		guard version < current, let first = log.firstIndex(where: { $0.version == version + 1 }), log.last?.version == current else { return nil }
		return ranges.map { r in
			var lo = r.lowerBound, hi = r.upperBound
			for (_, changes) in log[first...] {
				lo = changes.map(lo, bias: .after)
				hi = max(lo, changes.map(hi, bias: .before))
			}
			return lo..<hi
		}
	}

	static func diagnostic(_ d: Diagnostic, _ range: Range<Int>) -> EditorDiagnostic {
		let related = d.related.compactMap { r -> EditorDiagnostic.Related? in
			guard let url = URL(string: r.location.uri), url.isFileURL else { return nil }
			return EditorDiagnostic.Related(url: url, line: r.location.range.start.line, character: r.location.range.start.character, message: r.message)
		}
		let link = d.href.flatMap(URL.init(string:)).flatMap { ["http", "https"].contains($0.scheme?.lowercased()) ? $0 : nil }
		return EditorDiagnostic(range: range, severity: EditorDiagnostic.Severity(rawValue: d.severity.rawValue) ?? .error,
		                        message: d.message, source: d.source, code: d.code, link: link, related: related, unnecessary: d.unnecessary, data: d.json)
	}

	private func clearProblems() {
		guard !problems.isEmpty || opened.values.contains(where: { $0.doc?.text.hasDiagnostics == true }) else { return }
		problems = [:]
		for entry in opened.values { entry.doc?.text.setServerDiagnostics([]) }
		for handler in onProblems { handler() }
	}

	func adopt(_ url: URL) { adopted.insert(url.standardizedFileURL.path) }

	static func uri(_ url: URL) -> String { url.standardizedFileURL.absoluteString }

	/// The running server that has `doc` open, with its URI there.
	func endpoint(for doc: FileDocument) -> (server: LanguageServer, uri: String)? {
		guard let server, let entry = opened[ObjectIdentifier(doc)], entry.doc === doc else { return nil }
		return (server, entry.uri)
	}

	/// Go symbols of the project matching `query`, from the running server (none without one).
	func workspaceSymbols(_ query: String) async -> [WorkspaceSymbol] {
		guard let server, let project, !query.isEmpty else { return [] }
		let json = try? await server.request("workspace/symbol", ["query": .string(query)])
		return WorkspaceSymbol.list(json).filter { $0.location.url.map(project.contains) == true }
	}

	/// FSEvents paths of the project: the server learns about files changed outside the editor
	/// (`git checkout`, go.mod) when it asked for them.
	func filesChanged(_ paths: [String]) {
		guard let server, server.wantsFileEvents else { return }
		let events = paths.filter { !$0.contains("/.git/") }.map { path -> (URL, FileChangeType) in
			(URL(fileURLWithPath: path), FileManager.default.fileExists(atPath: path) ? .changed : .deleted)
		}
		if !events.isEmpty { server.filesChanged(events) }
	}

	// MARK: Server

	private func locate() {
		switch status {
		case .locating, .installing, .missing: return
		default: break
		}
		setStatus(.locating)
		let revision = project?.toolchainRevision
		Task {
			guard let tools = await project?.toolEnvironment() else { return }
			let (env, environment) = tools
			let found = await Task.detached(priority: .userInitiated) {
				(Gopls.locate(which: env.which, environment: environment, home: NSHomeDirectory()), env.which("go") != nil)
			}.value
			// Another toolchain was chosen meanwhile. `reload` looks again.
			guard revision == project?.toolchainRevision else { return }
			guard let project, project.isTrusted, !closed, server == nil else {
				if status == .locating { setStatus(.idle) }
				return
			}
			guard let path = found.0 else {
				append("gopls not found in PATH, $GOBIN, $GOPATH/bin or ~/go/bin")
				setStatus(.missing(goInstalled: found.1))
				return
			}
			launch(path, environment: environment, root: project.url)
			sync()
		}
	}

	/// Events of a stopped server arrive late. Only the current generation's count.
	private var generation = 0

	private func launch(_ path: String, environment: [String: String], root: URL) {
		generation += 1
		let gen = generation
		var handlers = LanguageServerHandlers()
		handlers.log = { [weak self] line in Self.main { self?.append(line) } }
		handlers.state = { [weak self] state in
			Self.main {
				guard let self, gen == self.generation, self.server != nil else { return }
				if state != .running { self.progress.reset() }
				if case .failed = state { self.clearProblems() }
				self.setStatus(.server(state))
				if state == .running { self.refreshSemanticTokens() }
			}
		}
		handlers.progress = { [weak self] event in
			Self.main {
				guard let self, gen == self.generation, self.server != nil else { return }
				self.progress.apply(event)
				self.notify()
			}
		}
		handlers.diagnostics = { [weak self] report in
			Self.main {
				guard let self, gen == self.generation, self.server != nil else { return }
				self.received(report)
			}
		}
		handlers.applyEdit = { [weak self] json in
			guard let edit = WorkspaceEdit(json) else { return false }
			return await MainActor.run {
				guard let self, gen == self.generation, let server = self.server else { return false }
				if let problem = WorkspaceEditor.apply(edit, encoding: server.positionEncoding) {
					self.append(problem)
					return false
				}
				return true
			}
		}
		handlers.showDocument = { [weak self] url, line in
			await MainActor.run {
				guard let self, gen == self.generation else { return false }
				switch url.scheme?.lowercased() {
				case "file":
					(NSApp.delegate as? AppDelegate)?.open(url.standardizedFileURL, line: line, from: self.project)
					return true
				case "http", "https":
					guard Gopls.mayOpen(url) else {
						self.append("refused to open \(url.absoluteString)")
						return false
					}
					return NSWorkspace.shared.open(url)
				default:
					return false
				}
			}
		}
		append("starting \(path)")
		let server = LanguageServer(command: ServerCommand(executable: URL(fileURLWithPath: path), environment: environment, directory: root),
		                            root: root, initializationOptions: Gopls.initializationOptions, settings: Gopls.settings,
		                            handlers: handlers)
		self.server = server
		server.start()
	}

	/// Starts again after crashes or a failed start. Looks for gopls again when it was missing.
	func restart() {
		if let server {
			append("restart requested")
			server.restart()
		} else {
			if case .missing = status { setStatus(.idle) }
			sync()
		}
	}

	/// Starts over with the project's current toolchain. A running installation goes on.
	func reload() {
		guard status != .installing else { return }
		shutDown(log: "toolchain changed")
		sync()
	}

	/// Runs `go install` of gopls (`Gopls.installArguments`) in the home folder (the user agreed),
	/// then starts gopls.
	func installGopls() {
		guard case .missing(true) = status else { return }
		setStatus(.installing)
		Task {
			guard let tools = await project?.toolEnvironment() else { return }
			let (env, environment) = tools
			guard let go = env.which("go") else {
				setStatus(.missing(goInstalled: false))
				return
			}
			append("go " + Gopls.installArguments.joined(separator: " "))
			let ok = await Self.run(go, Gopls.installArguments, environment: environment) { [weak owner = self] line in
				Self.main { owner?.append(line) }
			}
			guard !closed else { return }
			append(ok ? "gopls installed" : "go install failed")
			ToolsModel.shared.refresh()
			setStatus(ok ? .idle : .missing(goInstalled: true))
			if ok { sync() }
		}
	}

	private func shutDown(log reason: String) {
		clearProblems()
		for entry in opened.values {
			entry.doc?.text.onTextEdit = nil
			entry.doc?.text.showsDiagnostics = false
			entry.doc?.text.setSemanticTokens([])
		}
		for task in semanticTasks.values { task.cancel() }
		semanticTasks = [:]
		opened = [:]
		edits = [:]
		progress.reset()
		if let server {
			self.server = nil
			append("stopping (\(reason))")
			Task { await server.stop() }
		}
		setStatus(.idle)
	}

	/// The project closes: the server shuts down.
	func close() {
		shutDown(log: "project closed")
		closed = true
		for observer in observers { NotificationCenter.default.removeObserver(observer) }
		observers = []
	}

	// MARK: Status and log

	private func setStatus(_ new: Status) {
		guard new != status else { return }
		status = new
		notify()
	}

	private func notify() {
		for handler in onUpdate { handler() }
	}

	private func append(_ line: String) {
		let entry = time.string(from: Date()) + "  " + line
		log.append(entry)
		if log.count > Self.logLimit { log.removeFirst(log.count - Self.logLimit) }
		onLog?(entry)
	}

	private nonisolated static func main(_ work: @escaping @MainActor @Sendable () -> Void) {
		DispatchQueue.main.async { MainActor.assumeIsolated(work) }
	}

	/// Runs a tool in the home folder. Output lines go to `line`.
	private static func run(_ path: String, _ arguments: [String], environment: [String: String],
	                        line: @escaping @Sendable (String) -> Void) async -> Bool {
		await withCheckedContinuation { continuation in
			// Not on the cooperative pool: a download takes minutes.
			DispatchQueue.global(qos: .userInitiated).async {
				let report: @Sendable (Data) -> Void = { data in
					for text in String(decoding: data, as: UTF8.self).split(separator: "\n") { line(String(text)) }
				}
				let result = ToolProcess.run(path, arguments, environment: environment,
				                             directory: FileManager.default.homeDirectoryForCurrentUser,
				                             timeout: 900, onOutput: report, onError: report)
				continuation.resume(returning: result?.status == 0)
			}
		}
	}
}
