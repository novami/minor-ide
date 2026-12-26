import AppKit

/// One language server of a project, gopls or TypeScript. It starts when the first file of its kind in
/// a trusted project is shown in an editor and runs until the project closes or is restricted, the one of
/// TypeScript, which takes much memory, only while such a file is shown.
/// Shown files are opened in the server, edits and saves follow them, FSEvents become watched
/// file changes. Status and progress go to the status bars, the log to the Language Servers panel.
@MainActor
final class LanguageServices {
	enum Status: Equatable {
		/// No server needed yet (no such file shown, or Restricted Mode).
		case idle
		case locating
		/// Not found. `canInstall` says whether Go or Node is there to install it.
		case missing(canInstall: Bool)
		case installing
		case server(ServerState)
	}

	let kind: LanguageServerKind
	private(set) weak var project: Project?
	private(set) var status: Status = .idle
	/// Work in progress, a crash or a missing install.
	var needsAttention: Bool {
		switch status {
		case .idle, .locating, .server(.stopped): false
		case .server(.running): progress.text != nil
		default: true
		}
	}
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

	init(_ kind: LanguageServerKind, project: Project) {
		self.kind = kind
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

	/// Opens shown project files the server handles and closes the rest. Starts the server when
	/// the first such file shows, stops it in Restricted Mode.
	func sync() {
		guard let project, !closed else { return }
		guard project.isTrusted else { return shutDown(log: "restricted mode") }
		let wanted = FileDocument.all.filter { doc in
			guard let url = doc.url, project.contains(url) || adopted.contains(url.standardizedFileURL.path),
			      !doc.text.views.isEmpty else { return false }
			return kind.languageID(for: url, in: project.url) != nil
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
			// gopls knows files that are closed, TypeScript says nothing about them any more.
			if kind == .typeScript { forgetProblems(of: entry.uri) }
		}
		// Started for a file of a part of the project without Vue.
		if server != nil, !knowsVue, let vue = wanted.first(where: { $0.url?.pathExtension.lowercased() == "vue" })?.url {
			shutDown(log: "a file of Vue is shown")
			return locate(for: vue)
		}
		stopWhenUnused(wanted.isEmpty)
		guard let server else {
			if let url = wanted.first?.url { locate(for: url) }
			return
		}
		for doc in wanted where opened[ObjectIdentifier(doc)] == nil {
			guard let url = doc.url, let languageID = kind.languageID(for: url, in: project.url) else { continue }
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
				defer { project.showLinters(in: doc) }
				text.setServerDiagnostics(zip(report.diagnostics, report.diagnostics.map { text.rope.range(of: $0.range, encoding: encoding) }).map(Self.diagnostic))
			}
		}
	}

	/// Closing the last file and opening another one soon should not start it over.
	static var unusedDelay = Duration.seconds(60)
	private var unused: Task<Void, Never>?

	private func stopWhenUnused(_ isUnused: Bool) {
		guard isUnused, kind == .typeScript, server != nil else {
			unused?.cancel()
			unused = nil
			return
		}
		guard unused == nil else { return }
		unused = Task { [weak self] in
			try? await Task.sleep(for: Self.unusedDelay)
			guard !Task.isCancelled else { return }
			self?.unused = nil
			self?.shutDown(log: "no file of it is shown")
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
			// The type of a whole object says little and pushes the code away.
			text.setInlayHints(kind == .typeScript ? hints.filter { !$0.label.hasSuffix("…") } : hints)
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

	/// What the companion of the server says about files both know.
	private var companionProblems: [String: PublishedDiagnostics] = [:]
	private var ownProblems: [String: PublishedDiagnostics] = [:]

	private func forgetProblems(of uri: String) {
		(ownProblems[uri], companionProblems[uri]) = (nil, nil)
		guard problems.removeValue(forKey: uri) != nil else { return }
		for handler in onProblems { handler() }
	}

	private func received(_ report: PublishedDiagnostics, ofCompanion: Bool = false) {
		// One on the way when its file was closed.
		if kind == .typeScript, !opened.values.contains(where: { $0.uri == report.uri }) { return }
		var report = kind == .typeScript && !knowsVue ? report.filtered(TypeScriptServer.isReported) : report
		let uri = report.uri
		if ofCompanion { companionProblems[uri] = report } else if knowsVue { ownProblems[uri] = report }
		let other = ofCompanion ? ownProblems[uri] : companionProblems[uri]
		if let entry = opened.values.first(where: { $0.uri == uri }), let doc = entry.doc {
			func current(_ report: PublishedDiagnostics) -> [EditorDiagnostic]? {
				guard let ranges = report.ranges, let version = report.version, let now = moved(ranges, uri: uri, from: version, to: doc.text.version) else { return nil }
				return zip(report.diagnostics, now).map(Self.diagnostic)
			}
			// Too old to move to the current text: the server publishes again for the newer one.
			if let found = current(report) {
				doc.text.setServerDiagnostics(found + (other.flatMap(current) ?? []))
				project?.showLinters(in: doc)
			}
		}
		if let other {
			report.diagnostics += other.diagnostics
			report.ranges = nil
		}
		problems[uri] = report.diagnostics.isEmpty ? nil : report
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
		(ownProblems, companionProblems) = ([:], [:])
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

	/// Symbols of the project matching `query`, from the running server (none without one).
	func workspaceSymbols(_ query: String) async -> [WorkspaceSymbol] {
		guard let server, let project, !query.isEmpty else { return [] }
		let json = try? await server.request("workspace/symbol", ["query": .string(query)])
		return WorkspaceSymbol.list(json).filter { $0.location.url.map(project.contains) == true }
	}

	/// What the server changes when a file or folder gets another path, nil without one that knows. Throws when it does not answer.
	func imports(moving old: URL, to new: URL) async throws -> (edit: WorkspaceEdit, encoding: PositionEncoding)? {
		guard kind == .typeScript, let server else { return nil }
		guard server.isRunning else { throw LSPError.notRunning }
		guard server.changesImports else { return nil }
		return (try await server.imports(moving: old, to: new), server.positionEncoding)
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

	private enum Found {
		case program(String, arguments: [String], options: JSONValue, settings: JSONValue, vue: URL? = nil, note: String? = nil)
		case missing(canInstall: Bool, note: String)
	}

	/// `file` is the first one shown: its TypeScript is the one that runs.
	private nonisolated static func find(_ kind: LanguageServerKind, for file: URL, in root: URL, _ env: LoginEnvironment, _ environment: [String: String]) -> Found {
		switch kind {
		case .go:
			guard let path = Gopls.locate(which: env.which, environment: environment, home: NSHomeDirectory()) else {
				return .missing(canInstall: env.which("go") != nil, note: "gopls not found in PATH, $GOBIN, $GOPATH/bin or ~/go/bin")
			}
			return .program(path, arguments: [], options: Gopls.initializationOptions, settings: Gopls.settings)
		case .typeScript:
			let node = ToolCheck.run("node", arguments: ["--version"], minimum: TypeScriptServer.minimumNode, environment: environment, which: env.which)
			guard let path = node.path, node.status == .ok else {
				return .missing(canInstall: false, note: "Node.js \(TypeScriptServer.minimumNode) or newer not found in PATH" + (node.version.map { ", only \($0)" } ?? ""))
			}
			let folder = TypeScriptServer.folder(in: AppData.folder)
			guard let program = TypeScriptServer.program(in: folder) else {
				let npm = env.which("npm") != nil
				return .missing(canInstall: npm, note: npm ? "the server is not installed" : "npm not found in PATH")
			}
			let library = TypeScriptServer.library(for: file, in: root, installed: folder), vue = TypeScriptServer.needsVue(for: file, in: root)
			return .program(path, arguments: [program.path, "--stdio"], options: TypeScriptServer.initializationOptions(library: library.path, vueFrom: vue ? folder : nil),
			                settings: [:], vue: vue ? TypeScriptServer.vueProgram(in: folder) : nil,
			                note: library.skipped.map { "TypeScript \($0) of the project has no tsserver, \(TypeScriptServer.typeScriptVersion) runs instead" }
			                	?? "TypeScript in \(library.path.path)")
		}
	}

	private func locate(for file: URL) {
		switch status {
		case .locating, .installing, .missing: return
		default: break
		}
		setStatus(.locating)
		let revision = project?.toolchainRevision
		Task {
			guard let tools = await project?.toolEnvironment(), let root = project?.url else { return }
			let (env, environment) = tools, kind = kind
			let found = await Task.detached(priority: .userInitiated) { Self.find(kind, for: file, in: root, env, environment) }.value
			// Another toolchain was chosen meanwhile. `reload` looks again.
			guard revision == project?.toolchainRevision else { return }
			guard let project, project.isTrusted, !closed, server == nil else {
				if status == .locating { setStatus(.idle) }
				return
			}
			switch found {
			case .missing(let canInstall, let note):
				append(note)
				setStatus(.missing(canInstall: canInstall))
			case .program(let path, let arguments, let options, let settings, let vue, let note):
				if let note { append(note) }
				let command = ServerCommand(executable: URL(fileURLWithPath: path), arguments: arguments, environment: environment, directory: project.url)
				let second = vue.map { ServerCommand(executable: command.executable, arguments: [$0.path, "--stdio"], environment: environment, directory: project.url) }
				launch(command, root: project.url, options: options, settings: settings, vue: second)
				sync()
			}
		}
	}

	/// Events of a stopped server arrive late. Only the current generation's count.
	private var generation = 0

	private func launch(_ command: ServerCommand, root: URL, options: JSONValue, settings: JSONValue, vue: ServerCommand?) {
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
				if let problem = WorkspaceEditor.apply(edit, encoding: server.positionEncoding, title: WorkspaceEditor.command) {
					self.append(problem)
					return false
				}
				return true
			}
		}
		handlers.configuration = { section, uri in
			guard section == "formattingOptions", let url = URL(string: uri) else { return nil }
			return await MainActor.run { FileDocument.document(for: url)?.format.options }
		}
		handlers.showDocument = { [weak self] url, line in
			await MainActor.run {
				guard let self, gen == self.generation else { return false }
				switch url.scheme?.lowercased() {
				case "file":
					(NSApp.delegate as? AppDelegate)?.open(url.standardizedFileURL, line: line, from: self.project)
					return true
				case "http", "https":
					guard self.kind == .go, Gopls.mayOpen(url) else {
						self.append("refused to open \(url.absoluteString)")
						return false
					}
					return NSWorkspace.shared.open(url)
				default:
					return false
				}
			}
		}
		append("starting " + ([command.executable.path] + command.arguments).joined(separator: " "))
		let server = LanguageServer(command: command, root: root, initializationOptions: options, settings: settings, handlers: handlers)
		knowsVue = vue != nil
		if let vue { server.companion = CompanionServer(vueServer(vue, beside: server, root: root), ending: ".vue") }
		self.server = server
		server.start()
	}

	/// Whether the running server understands Vue.
	private var knowsVue = false

	/// The server of Vue asks TypeScript through the client.
	private func vueServer(_ command: ServerCommand, beside server: LanguageServer, root: URL) -> LanguageServer {
		let gen = generation
		let answering = Answering()
		var handlers = LanguageServerHandlers()
		handlers.log = { [weak self] line in Self.main { self?.append("vue: " + line) } }
		handlers.diagnostics = { [weak self] report in
			Self.main {
				guard let self, gen == self.generation, self.server != nil else { return }
				self.received(report, ofCompanion: true)
			}
		}
		handlers.configuration = server.handlers.configuration
		handlers.notification = { [weak server] method, params in
			guard method == "tsserver/request", let call = params.arrayValue?.first?.arrayValue ?? params.arrayValue, call.count > 1 else { return }
			Task {
				let arguments: JSONValue = [call[1], call.count > 2 ? call[2] : .null, ["isAsync": true, "lowPriority": true]]
				let answer = try? await server?.whenRunning().request("workspace/executeCommand", ["command": "typescript.tsserverRequest", "arguments": arguments])
				answering.server?.notify("tsserver/response", [[call[0], answer?["body"] ?? .null]])
			}
		}
		append("vue: " + command.arguments.joined(separator: " "))
		let vue = LanguageServer(command: command, root: root, settings: TypeScriptServer.vueSettings, handlers: handlers)
		answering.server = vue
		return vue
	}

	/// The server that waits for an answer, known only once it is made with what answers it.
	private nonisolated final class Answering: @unchecked Sendable {
		weak var server: LanguageServer?
	}

	/// Starts again after crashes or a failed start. Looks for it again when it was missing.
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

	/// Downloads the server (the user agreed), then starts it: gopls by `go install`, the one of TypeScript
	/// by npm into the folder of the application.
	func install() {
		guard case .missing(true) = status else { return }
		setStatus(.installing)
		Task {
			guard let tools = await project?.toolEnvironment() else { return }
			let (env, environment) = tools
			let line: @Sendable (String) -> Void = { [weak owner = self] line in Self.main { owner?.append(line) } }
			let ok: Bool?
			switch kind {
			case .go:
				guard let go = env.which("go") else {
					ok = nil
					break
				}
				append("go " + Gopls.installArguments.joined(separator: " "))
				ok = await Self.run(go, Gopls.installArguments, environment: environment, line: line)
			case .typeScript:
				guard let npm = env.which("npm") else {
					ok = nil
					break
				}
				append("npm install " + TypeScriptServer.packages)
				do {
					let staging = try TypeScriptServer.prepare(in: AppData.folder)
					let isDone = await Self.run(npm, TypeScriptServer.installArguments, environment: environment, directory: staging, line: line)
					let isComplete = await Task.detached { TypeScriptServer.finish(staging, in: AppData.folder) }.value
					ok = isDone && isComplete
				} catch {
					append(error.localizedDescription)
					ok = false
				}
			}
			guard !closed else { return }
			guard let ok else { return setStatus(.missing(canInstall: false)) }
			append(kind.name + (ok ? " installed" : " could not be installed"))
			ToolsModel.shared.refresh()
			setStatus(ok ? .idle : .missing(canInstall: true))
			if ok {
				sync()
				(NSApp.delegate as? AppDelegate)?.installed(kind)
			}
		}
	}

	/// Another project installed what was missing here.
	func foundElsewhere() {
		if case .missing = status { restart() }
	}

	private func shutDown(log reason: String) {
		unused?.cancel()
		unused = nil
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

	/// Runs a tool outside of the project, in the home folder unless said. Output lines go to `line`.
	private static func run(_ path: String, _ arguments: [String], environment: [String: String],
	                        directory: URL = FileManager.default.homeDirectoryForCurrentUser,
	                        line: @escaping @Sendable (String) -> Void) async -> Bool {
		await withCheckedContinuation { continuation in
			// Not on the cooperative pool: a download takes minutes.
			DispatchQueue.global(qos: .userInitiated).async {
				let report: @Sendable (Data) -> Void = { data in
					for text in String(decoding: data, as: UTF8.self).split(separator: "\n") { line(String(text)) }
				}
				let result = ToolProcess.run(path, arguments, environment: environment,
				                             directory: directory,
				                             timeout: 900, onOutput: report, onError: report)
				continuation.resume(returning: result?.status == 0)
			}
		}
	}
}
