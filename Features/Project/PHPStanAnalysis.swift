import Foundation

/// Runs PHPStan over a project's saved files, or over the whole project on request, and
/// keeps what it found. Only a trusted project with a PHPStan configuration is analysed.
@MainActor
final class PHPStanAnalysis {
	enum Status: Equatable {
		case idle, running, notFound, noResult
		/// What PHPStan said when it could not analyse, or its problems without a line.
		case failed(String)
	}

	/// The problems of one file as it was when analysed.
	struct Found {
		let problems: [PHPStan.Problem]
		let stamp: FileStamp
	}

	private static let fileTimeout: TimeInterval = 180
	private static let projectTimeout: TimeInterval = 1800

	private unowned let project: Project
	private(set) var status = Status.idle {
		didSet { notify() }
	}
	/// By path relative to the project.
	private(set) var results: [String: Found] = [:]
	var onChange: [() -> Void] = []
	/// A run has finished with a report.
	private(set) var hasReport = false
	/// Saved files not analysed yet.
	private var pending: Set<String> = []
	private var wantsProject = false
	private var analysingProject = false
	private var task: Task<Void, Never>?
	private var token = CancelToken()
	private var observer: (any NSObjectProtocol)?

	var isRunning: Bool { task != nil }
	var canAnalyse: Bool { project.isTrusted && PHPStan.isConfigured(project.url) }

	init(project: Project) {
		self.project = project
		observer = NotificationCenter.default.addObserver(forName: FileDocument.didSave, object: nil, queue: .main) { [weak self] note in
			guard let doc = note.object as? FileDocument else { return }
			MainActor.assumeIsolated { self?.saved(doc) }
		}
	}

	isolated deinit {
		token.cancel()
		if let observer { NotificationCenter.default.removeObserver(observer) }
	}

	private func saved(_ doc: FileDocument) {
		guard let path = path(of: doc), canAnalyse else { return }
		pending.insert(path)
		// An older run of single files starts again with this one; the project run goes on.
		if !analysingProject { token.cancel() }
		start()
	}

	func analyseProject() {
		guard canAnalyse else { return }
		wantsProject = true
		token.cancel()
		start()
	}

	/// Ends the analysis; what was found before stays.
	func stop() {
		pending = []
		wantsProject = false
		token.cancel()
		task?.cancel()
		task = nil
		analysingProject = false
		status = .idle
	}

	/// Stops and forgets everything (Restricted Mode, closing the project).
	func reset() {
		let had = Array(results.keys)
		results = [:]
		hasReport = false
		stop()
		show(had)
	}

	/// Files deleted or written since their analysis lose their problems.
	func filesChanged(_ paths: [String]) {
		guard !results.isEmpty else { return }
		let changed = paths.compactMap(project.paths.relative)
		let outdated = results.filter { path, found in
			changed.contains { path == $0 || path.hasPrefix($0 + "/") } && FileStamp(url(path)) != found.stamp
		}
		guard !outdated.isEmpty else { return }
		for path in outdated.keys { results[path] = nil }
		notify()
	}

	/// Puts the problems into a document that still has the analysed text.
	func show(in doc: FileDocument) {
		guard let path = path(of: doc), !doc.isEdited else { return }
		let found = results[path]
		if let found, let url = doc.url, FileStamp(url) != found.stamp { return }
		doc.text.setDiagnostics(Self.diagnostics(found?.problems ?? [], in: doc.text.rope), from: PHPStan.source)
		// Brings back what the built-in check left to a problem that is gone.
		doc.text.scheduleSyntaxCheck()
	}

	/// Each problem underlines its line without the indentation.
	static func diagnostics(_ problems: [PHPStan.Problem], in rope: Rope) -> [EditorDiagnostic] {
		problems.map { problem in
			let line = rope.lineRange(min(problem.line, rope.lineCount) - 1)
			let indent = rope.bytes(in: line).prefix { $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\t") }.count
			return EditorDiagnostic(range: line.lowerBound + indent..<line.upperBound, severity: .error, message: problem.message,
			                        source: PHPStan.source, code: problem.identifier)
		}
	}

	private func path(of doc: FileDocument) -> String? {
		guard let url = doc.url, PHPAutoload.isPHP(url.lastPathComponent), project.contains(url),
		      let path = project.paths.relative(url.standardizedFileURL.path),
		      !path.split(separator: "/").contains("vendor") else { return nil }
		return path
	}

	private func url(_ path: String) -> URL { project.url.appendingPathComponent(path) }

	private func start() {
		guard task == nil else { return }
		task = Task { [weak self] in
			while !Task.isCancelled {
				// Saves that come together (Save All) are analysed at once.
				try? await Task.sleep(for: .milliseconds(300))
				guard !Task.isCancelled, let self else { return }
				guard wantsProject || !pending.isEmpty else {
					task = nil
					notify()
					return
				}
				await run()
			}
		}
	}

	private func run() async {
		guard canAnalyse else { return stop() }
		token = CancelToken()
		let token = token, whole = wantsProject
		analysingProject = whole
		// The project run covers the files saved before it.
		if whole { pending = [] }
		let files = whole ? [] : pending.sorted()
		status = .running
		let (login, environment) = await project.toolEnvironment()
		guard !token.isCancelled else { return }
		let root = project.url
		var container: PHPContainer?
		if project.phpService != nil {
			let found = await project.phpContainer(login: login, environment: environment)
			guard !token.isCancelled else { return }
			switch found {
			case .success(let found): container = found
			case .failure(let failure):
				stop()
				status = .failed(failure.message)
				return
			}
		}
		// In a container the project's PHPStan, else the one on its PATH.
		let installed = container == nil ? login.which : { $0 }
		guard let binary = PHPStan.binary(root: root, which: installed) else {
			stop()
			status = .notFound
			return
		}
		let started = Date(), timeout = whole ? Self.projectTimeout : Self.fileTimeout, service = container
		let result = await withCheckedContinuation { done in
			DispatchQueue.global(qos: .utility).async {
				done.resume(returning: PHPStan.analyse(files, binary: binary, root: root, environment: environment,
				                                       container: service, timeout: timeout, cancel: token))
			}
		}
		// Stopped, or replaced by a newer run.
		guard !token.isCancelled, canAnalyse else { return }
		analysingProject = false
		if whole { wantsProject = false } else { pending.subtract(files) }
		switch result {
		case .success(let report):
			hasReport = true
			keep(report, analysed: files, whole: whole, started: started)
			status = report.general.isEmpty ? .idle : .failed(report.general.joined(separator: "\n"))
		case .failure(.noResult): status = .noResult
		case .failure(.output(let said)): status = .failed(said)
		}
	}

	private func keep(_ report: PHPStan.Report, analysed: [String], whole: Bool, started: Date) {
		let old = whole ? Array(results.keys) : analysed
		for path in old { results[path] = nil }
		for (path, problems) in report.files {
			// Written during the run: the lines may not fit any more.
			guard let stamp = FileStamp(url(path)), stamp.date.map({ $0 <= started }) ?? false else { continue }
			results[path] = Found(problems: problems, stamp: stamp)
		}
		show(old + report.files.keys)
	}

	private func show(_ paths: [String]) {
		let changed = Set(paths)
		for doc in FileDocument.all {
			guard let path = path(of: doc), changed.contains(path) else { continue }
			show(in: doc)
		}
	}

	private func notify() {
		for handler in onChange { handler() }
	}
}
