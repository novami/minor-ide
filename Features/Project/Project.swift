import AppKit

/// An open folder: the file tree shared by the project's tabs, which folders are expanded,
/// and an FSEvents watch that refreshes loaded folders when files change on disk.
@MainActor
final class Project {
	let root: FileNode
	/// Called with the folders whose children changed (the sidebar reloads them).
	var onChange: [(FileNode) -> Void] = []
	/// Called with every changed path (open windows compare their files with the disk).
	var onFiles: (([String]) -> Void)?
	/// Called after the project was trusted or restricted (its windows update the banner).
	var onTrustChange: [() -> Void] = []
	/// Called when the checked-out branch changed (the status bars show it).
	var onGitHeadChange: [() -> Void] = []
	/// The checked-out branch, nil in Restricted Mode or outside a repository.
	private(set) var gitHead: GitHead?
	private var watcher: FileWatcher?
	/// The Git directory of a worktree or submodule, which lies outside the folder.
	private var gitWatcher: FileWatcher?
	private let trust: ProjectTrust
	/// Every file of the project, for Open Quickly.
	let paths: PathIndex
	/// Project files used most recently first (relative paths), ranked higher in Open Quickly.
	private(set) var recentFiles: [String] = []

	/// Declarations of the project's PHP code, built once a PHP, NEON or Latte file is opened. It only reads
	/// files, so it works in Restricted Mode too.
	private(set) var php: PHPIndexer?

	/// Indexes the project's PHP files, on the first PHP file opened or on Go to Symbol.
	@discardableResult
	func startPHPIndex() -> PHPIndexer {
		if let php { return php }
		let indexer = PHPIndexer(paths: paths)
		indexer.observe { [weak self] in
			Task { @MainActor in self?.inspectPHP() }
		}
		indexer.start()
		php = indexer
		loadPHPStubs()
		_ = phpstan // analyses the files saved from now on
		return indexer
	}

	func noteOpened(_ file: URL) {
		let name = file.lastPathComponent
		let namesPHP = PHPAutoload.isPHP(name) || PHPReading.isNEON(name) || name.hasSuffix(".latte")
		if php == nil, namesPHP, contains(file) {
			startPHPIndex()
		} else if namesPHP {
			loadMissingPHPStubs(after: 30)
		}
		remember(file)
	}

	/// Built-in functions and classes of the project's PHP. Starting PHP needs a trusted project.
	private func loadPHPStubs() {
		guard isTrusted, php != nil else { return }
		let revision = toolchainRevision
		stubsTried = Date()
		Task {
			let (env, environment) = await toolEnvironment()
			let binary: String?, container: PHPContainer?
			if phpService != nil {
				// The service may not run yet: `loadMissingPHPStubs` tries again.
				container = try? await phpContainer(login: env, environment: environment).get()
				binary = container?.docker
			} else {
				container = nil
				binary = env.which("php")
			}
			guard let binary else { return }
			let stubs = await Task.detached(priority: .utility) {
				PHPStubs.file(php: binary, environment: environment, container: container)
			}.value
			guard let stubs, self.isTrusted, revision == self.toolchainRevision else { return }
			self.stubsRevision = revision
			self.php?.addStubs(stubs)
		}
	}

	/// The toolchain choice the stubs were loaded for, and when loading last started.
	private var stubsRevision: Int?
	private var stubsTried = Date.distantPast

	/// Tries again for a service that did not run: after a Compose command, or when a file
	/// is opened a while later.
	func loadMissingPHPStubs(after pause: TimeInterval = 0) {
		guard stubsRevision != toolchainRevision, phpService != nil, Date().timeIntervalSince(stubsTried) > pause else { return }
		loadPHPStubs()
	}

	/// The Compose service whose PHP the project uses, nil for a PHP of this Mac.
	var phpService: String? { isTrusted ? PHPContainer.selection(project: url) : nil }

	/// The chosen service as it is declared now. A failure says why it cannot be used: the
	/// tools never fall back to another PHP.
	func phpContainer(login: LoginEnvironment, environment: [String: String]) async -> Result<PHPContainer, DockerFailure> {
		guard let name = phpService else { return .failure(DockerFailure(Strings.docker.phpRestricted)) }
		guard let docker = login.which("docker") else { return .failure(DockerFailure(Strings.docker.notInstalled)) }
		let tool = DockerTool(path: docker, environment: environment), root = url
		let declared = await Task.detached(priority: .userInitiated) { tool.composeConfiguration(root) }.value
		return declared.flatMap { services in
			guard let service = services.first(where: { $0.name == name }) else {
				return .failure(DockerFailure(Strings.docker.phpNoService(name: name)))
			}
			guard let container = PHPContainer(docker: docker, service: service, root: root) else {
				return .failure(DockerFailure(Strings.docker.phpNotMounted(name: name)))
			}
			return .success(container)
		}
	}

	// MARK: Toolchains

	/// Counts the changes of the toolchain choice: work started before one is outdated.
	private(set) var toolchainRevision = 0

	/// The login shell environment and the one for the project's tools, with the toolchains
	/// chosen for a trusted project.
	func toolEnvironment() async -> (LoginEnvironment, [String: String]) {
		let (login, environment) = await ToolsModel.shared.processEnvironment()
		guard isTrusted else { return (login, environment) }
		let selection = Toolchains.selection(project: url)
		let chosen = Toolchains().apply(selection, to: login)
		guard chosen != login else { return (login, environment) }
		var merged = environment.merging(chosen.values) { $1 }
		// A GOROOT of another installation would redirect the chosen go.
		if selection[.go] != nil { merged["GOROOT"] = nil }
		return (chosen, merged)
	}

	/// Saves the choice and starts the tools again with it.
	func setToolchains(_ selection: [Toolchain: String], phpService service: String?) throws {
		guard isTrusted, selection != Toolchains.selection(project: url) || service != phpService else { return }
		try Toolchains.save(selection, project: url)
		if service != phpService { try PHPContainer.save(service, project: url) }
		toolchainRevision += 1
		loadPHPStubs()
		for analysis in analyses { analysis.reset() }
		languageServers.reload()
	}

	private func made<T>(_ stored: inout T?, _ make: () -> T) -> T {
		if let stored { return stored }
		let value = make()
		stored = value
		return value
	}

	private func remember(_ file: URL) {
		guard let rel = paths.relative(file.standardizedFileURL.path), !rel.isEmpty else { return }
		recentFiles.removeAll { $0 == rel }
		recentFiles.insert(rel, at: 0)
		if recentFiles.count > 50 { recentFiles.removeLast() }
	}

	init(root url: URL, trust: ProjectTrust = ProjectTrust()) {
		root = FileNode(url: url, isDirectory: true)
		self.trust = trust
		isTrusted = trust.isTrusted(url)
		paths = PathIndex(root: url, folders: isTrusted ? SearchFolders(project: url) : SearchFolders())
		paths.build()
		for file in NSDocumentController.shared.recentDocumentURLs.reversed() where contains(file) { remember(file) }
		watch()
		refreshGitHead()
		sweepTemporaryFiles()
		// Turning the blame column on loads the blame of the open files.
		blameObserver = NotificationCenter.default.addObserver(forName: .editorBlameDidChange, object: nil, queue: .main) { [weak self] _ in
			MainActor.assumeIsolated { self?.refreshGitBases() }
		}
	}

	private var blameObserver: NSObjectProtocol?

	/// Copies made for tools in a container, left in the project by an instance that ended.
	private func sweepTemporaryFiles() {
		guard isTrusted else { return }
		let folder = url.appendingPathComponent(".minoride")
		Task.detached(priority: .utility) { TemporaryFiles.sweep(folder) }
	}

	/// False = Restricted Mode (D18): nothing from the project may be run. Every feature that
	/// starts a process for the project (Git, gopls, tools, run, debugger) checks this first.
	private(set) var isTrusted: Bool

	func setTrusted(_ trusted: Bool) throws {
		try trust.setTrusted(trusted, url)
		isTrusted = trusted
		for handler in onTrustChange { handler() }
		choose(trusted ? SearchFolders(project: url) : SearchFolders())
		sweepTemporaryFiles()
		refreshGitHead()
		refreshGitBases()
		loadPHPStubs()
		if !trusted {
			for analysis in analyses { analysis.reset() }
			debugger.stop()
			runWatch.stop()
		}
		languageServers.sync()
	}

	/// Puts a folder into the search of the project or takes it out, also for the next time.
	func setSearched(_ searched: Bool, folder: String) throws {
		let folders = paths.scope.choosing(folder, searched: searched)
		try folders.save(project: url)
		choose(folders)
	}

	private func choose(_ folders: SearchFolders) {
		guard folders != paths.scope.folders else { return }
		paths.choose(folders)
		php?.start()
		fileKinds.notify()
	}

	/// Re-reads `HEAD` (only the file, no Git process). Called on start, trust change, window
	/// activation and when FSEvents reports a `HEAD` in the project.
	func refreshGitHead() {
		let head = isTrusted ? GitHead.read(for: url, within: url) : nil
		guard head != gitHead else { return }
		gitHead = head
		fileKinds.refresh()
		for handler in onGitHeadChange { handler() }
		refreshSyncCounts()
	}

	/// Commits waiting to be pushed and pulled, for the toolbar.
	private(set) var syncCounts = (ahead: 0, behind: 0)
	var onSyncChange: [() -> Void] = []
	private var countingSync = false
	private var recountSync = false

	/// Counts them again. Git runs only in a trusted repository (`gitHead` is set only there).
	func refreshSyncCounts() {
		guard gitHead != nil else { return setSyncCounts((0, 0)) }
		guard !countingSync else { return recountSync = true }
		countingSync = true
		let folder = url
		Task {
			let git = await ToolsModel.shared.gitTool()
			let counts = await Task.detached(priority: .utility) { git?.syncCounts(in: folder) }.value
			countingSync = false
			setSyncCounts(gitHead != nil ? counts ?? (0, 0) : (0, 0))
			if recountSync {
				recountSync = false
				refreshSyncCounts()
			}
		}
	}

	private func setSyncCounts(_ counts: (ahead: Int, behind: Int)) {
		guard counts != syncCounts else { return }
		syncCounts = counts
		for handler in onSyncChange { handler() }
	}

	/// The folder name unless the user renamed the project. Kept in UserDefaults, not in the project.
	var name: String { Self.customNames[url.path] ?? root.name }

	private static let customNamesKey = "projectNames"
	private static var customNames: [String: String] {
		UserDefaults.standard.dictionary(forKey: customNamesKey) as? [String: String] ?? [:]
	}

	/// An empty name goes back to the folder name.
	func rename(_ newName: String) {
		var names = Self.customNames
		let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
		names[url.path] = trimmed.isEmpty || trimmed == root.name ? nil : trimmed
		UserDefaults.standard.set(names, forKey: Self.customNamesKey)
	}
	var url: URL { root.url }

	func contains(_ file: URL) -> Bool {
		let path = file.standardizedFileURL.path
		return path == url.path || path.hasPrefix(url.path + "/")
	}

	/// Like `contains`, with symbolic links followed on both sides (a link inside the project
	/// can lead out of it).
	func containsResolved(_ file: URL) -> Bool {
		let path = file.resolvingSymlinksInPath().standardizedFileURL.path
		let base = url.resolvingSymlinksInPath().standardizedFileURL.path
		return path == base || path.hasPrefix(base + "/")
	}

	/// Re-reads loaded folders that FSEvents reported (or the parents of reported files).
	private func changed(_ paths: [String]) {
		onFiles?(paths)
		languageServers.filesChanged(paths)
		self.paths.update(changed: paths)
		php?.changed(paths)
		madeMigrations?.filesChanged(paths)
		for analysis in analyses { analysis.filesChanged(paths) }
		refreshNewFiles(paths)
		// What Git ignores does not change its state.
		if !paths.allSatisfy(fileKinds.isIgnored(path:)) {
			madeGit?.filesChanged()
			fileKinds.refresh()
		}
		if paths.contains(where: { $0.hasSuffix("/HEAD") }) { refreshGitHead() }
		// A commit, checkout or reset moved HEAD or a branch: the change gutters compare anew.
		if paths.contains(where: { $0.contains("/.git/") && ($0.hasSuffix("/HEAD") || $0.contains("/.git/refs/") || $0.hasSuffix("/packed-refs")) }) {
			refreshGitBases()
			refreshSyncCounts()
		}
		var folders: [FileNode] = []
		for path in paths {
			let u = URL(fileURLWithPath: path)
			guard let node = root.loadedNode(for: u) ?? root.loadedNode(for: u.deletingLastPathComponent()) else { continue }
			let folder = node.isDirectory ? node : (node.parent ?? root)
			if folder.isLoaded, !folders.contains(where: { $0 === folder }) { folders.append(folder) }
		}
		for folder in folders where folder.reload() {
			for handler in onChange { handler(folder) }
		}
	}

	private func watch() {
		watcher = FileWatcher(paths: [url.path]) { [weak self] paths in self?.changed(paths) }
		guard let git = GitHead.gitDirectory(for: url, within: url), !git.path.hasPrefix(url.standardizedFileURL.path + "/") else { return }
		gitWatcher = FileWatcher(paths: [git.path]) { [weak self] paths in self?.gitChanged(paths) }
	}

	/// `git add` or a commit there touches no file of the project.
	private func gitChanged(_ paths: [String]) {
		madeGit?.filesChanged()
		refreshNewFiles(paths)
		fileKinds.refresh()
		if paths.contains(where: { $0.hasSuffix("/HEAD") || $0.contains("/refs/") || $0.hasSuffix("/packed-refs") }) {
			refreshSyncCounts()
		}
		if paths.contains(where: { $0.hasSuffix("/HEAD") }) {
			refreshGitHead()
			refreshGitBases()
		}
	}

	/// Stops the watch. The project must not be used for events afterwards.
	/// The shell in the bottom panel, started when the first tab shows it.
	var terminal: ProjectTerminal { made(&madeTerminal) { ProjectTerminal(project: self) } }
	private(set) var madeTerminal: ProjectTerminal?

	/// Saves the project's edited files for a tool that reads them from disk. The name of
	/// one that cannot be saved without asking, nil when all are saved.
	func saveEditedFiles() -> String? {
		for doc in FileDocument.all {
			guard doc.isEdited, let url = doc.url, contains(url) || ScratchFiles.contains(url), !doc.autoSave() else { continue }
			return url.lastPathComponent
		}
		return nil
	}

	/// What Run › Run Again repeats.
	var lastRun: LastRun?

	// MARK: Change gutter

	/// Loads the committed version (HEAD) of an open project file for its change gutter.
	/// Nothing runs in Restricted Mode or outside a repository.
	func loadGitBase(_ doc: FileDocument) {
		guard let url = doc.url, containsResolved(url), isTrusted, gitHead != nil else {
			if doc.text.gitBase != nil { doc.text.gitBase = nil }
			if doc.text.newFileKind != nil { doc.text.newFileKind = nil }
			if !doc.text.blame.isEmpty { doc.text.blame = [] }
			return
		}
		doc.text.onGitKindChange = { NotificationCenter.default.post(name: .fileTabsDidChange, object: nil) }
		Task {
			guard let git = await ToolsModel.shared.gitTool() else { return }
			let (data, newKind) = await Task.detached(priority: .utility) {
				let data = git.headContents(of: url)
				return (data, data == nil ? git.newFileKind(of: url) : nil)
			}.value
			guard doc.url == url, self.isTrusted else { return }
			let charset = doc.format.charset
			let base = data.map { LineChanges.lines(TextFile.load($0, fallback: charset).text) }
			doc.text.gitBase = base
			if doc.text.newFileKind != newKind { doc.text.newFileKind = newKind }
			// Blame of HEAD for the blame column, not for huge files (git blame is slow there).
			guard EditorView.showsBlameColumn, let base, base.count <= 20_000 else { return doc.text.blame = [] }
			let blame = await Task.detached(priority: .utility) { () -> [GitBlameLine] in
				guard let root = git.repositoryRoot(of: url.deletingLastPathComponent()),
				      let path = GitHistoryWindow.repositoryPath(of: url, root: root) else { return [] }
				return (try? git.blame(path: path, revision: "HEAD", in: root).get()) ?? []
			}.value
			guard doc.url == url, self.isTrusted, doc.text.gitBase?.count == base.count else { return }
			doc.text.blame = blame.count == base.count ? blame : []
		}
	}

	private var gitBasesPending = false

	/// All open files of the project compare against HEAD again (once per burst of events).
	func refreshGitBases() {
		guard !gitBasesPending else { return }
		gitBasesPending = true
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
			guard let self else { return }
			gitBasesPending = false
			for doc in FileDocument.all { loadGitBase(doc) }
		}
	}

	/// The Git colours of the project's tree.
	private(set) lazy var fileKinds = GitFileKinds(project: self)
	private var newFilesPending = false

	/// Open files that HEAD does not have: `git add` or the first save changed how they stand in Git.
	private func refreshNewFiles(_ paths: [String]) {
		let isIndex = paths.contains { $0.hasSuffix("/index") }
		let changed = Set(paths)
		guard gitHead != nil, !newFilesPending, FileDocument.all.contains(where: { doc in
			doc.text.gitBase == nil && doc.url.map { isIndex || changed.contains($0.path) } == true
		}) else { return }
		newFilesPending = true
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
			guard let self else { return }
			newFilesPending = false
			for doc in FileDocument.all where doc.text.gitBase == nil && doc.url.map(contains) == true { loadGitBase(doc) }
		}
	}

	/// Find in Project, shared by the project's tabs like the terminal.
	private(set) lazy var findInFiles = FindInFiles(project: self)
	private(set) lazy var usages = UsagesPanel(project: self)
	private(set) lazy var outline = OutlinePanel()
	private(set) lazy var hierarchy = HierarchyPanel(project: self)
	private(set) lazy var calls = CallHierarchyPanel(project: self)
	private(set) lazy var xdebug = XdebugPanel(project: self)
	private(set) lazy var bookmarks = Bookmarks(project: self)
	private(set) lazy var problems = ProblemsPanel(project: self)
	private(set) lazy var testResults = TestsPanel(project: self)
	private(set) lazy var debugger = Debugger(project: self)
	private(set) lazy var debugPanel = DebugPanel(debugger: debugger)
	/// Git, Docker, SQL and the terminal are built on first use. `made…` is nil until then.
	var git: GitPanel { made(&madeGit) { GitPanel(project: self) } }
	private(set) var madeGit: GitPanel?
	var docker: DockerPanel { made(&madeDocker) { DockerPanel(project: self) } }
	private(set) var madeDocker: DockerPanel?
	/// Database connections, their browser in the right panel and the SQL results.
	private(set) lazy var databases = {
		let workspace = DatabaseWorkspace(project: self)
		watch(workspace)
		return workspace
	}()
	private(set) lazy var databaseBrowser = DatabaseBrowser(project: self)
	private(set) lazy var serverBrowser = ServerBrowser(project: self)
	/// Files of servers edited in the project's windows.
	private(set) lazy var remoteFiles = RemoteFiles(project: self)
	var historyWindow: SQLHistoryWindow?
	var diagramWindow: TableDiagramWindow?
	var comparisonWindow: SchemaComparisonWindow?
	/// What the SQL editors complete from.
	let sqlSchema = SQLSchemaCache()
	/// What they complete from while no connection is open.
	var migrations: ProjectMigrations { made(&madeMigrations) { ProjectMigrations(project: self) } }
	private(set) var madeMigrations: ProjectMigrations?
	let netteServiceCache = NetteServiceCache()
	var query: QueryPanel {
		made(&madeQuery) {
			let panel = QueryPanel(workspace: databases)
			panel.onSelect = { [weak self] in self?.checkSQL() }
			return panel
		}
	}
	private(set) var madeQuery: QueryPanel?
	/// Back and Forward of the project's windows.
	let jumps = JumpHistory()

	/// Static analysis of the project's PHP code, in a trusted project only.
	private(set) lazy var phpstan = ToolAnalysis(project: self, tool: .phpstan)
	/// The same of its Go code.
	private(set) lazy var golangci = ToolAnalysis(project: self, tool: .golangci)
	/// The same of its JavaScript, TypeScript and Vue files.
	private(set) lazy var oxlint = ToolAnalysis(project: self, tool: .oxlint)
	/// Of its Composer packages, when asked for.
	private(set) lazy var composerCheck = ToolAnalysis(project: self, tool: .composer)
	var analyses: [ToolAnalysis] { [phpstan, golangci, oxlint, composerCheck] }

	/// Puts back what a report of a language server replaced.
	func showLinters(in doc: FileDocument) {
		for analysis in [golangci, oxlint] where doc.url.map({ analysis.tool.accepts($0.path) }) == true { analysis.show(in: doc) }
	}

	/// gopls and the server of TypeScript.
	private(set) lazy var languageServers = ProjectLanguageServers(project: self)
	/// Their section of the bottom panel, shared by the project's tabs.
	private(set) lazy var languageServersPanel = LanguageServersPanel(servers: languageServers)

	/// The runs of GitHub Actions that the last push started.
	private(set) lazy var runWatch = RunWatch { [weak self] in self?.isTrusted == true }

	func close() {
		languageServers.close()
		runWatch.stop()
		for analysis in analyses { analysis.reset() }
		debugger.stop()
		madeGit?.stop()
		madeDocker?.stop()
		madeQuery?.stop(nil)
		diagramWindow?.window.close()
		comparisonWindow?.window.close()
		databases.close()
		php?.stop()
		php = nil
		madeTerminal?.stop()
		watcher?.stop()
		watcher = nil
		gitWatcher?.stop()
		gitWatcher = nil
	}
}
