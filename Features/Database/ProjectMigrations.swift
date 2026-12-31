import AppKit

/// The structure of the database as the SQL migrations of the project leave it. It stands in for the
/// chosen connection only while that is not open, the two are never mixed.
@MainActor
final class ProjectMigrations: NSObject {
	nonisolated enum Choice: Equatable, Sendable {
		case automatic, off
		/// Relative to the project, empty for the project itself.
		case folder(String)
	}

	nonisolated private static let key = "migrations"
	nonisolated private static let maxFile = 4 << 20

	/// Gone when the project closes while files are read.
	private weak var project: Project?
	private var reading: Task<MigrationSchema?, Never>?
	private var isRead = false
	/// What was read last, also while it is read anew.
	private(set) var schema: MigrationSchema?
	private var rows: PHPDatabase?
	/// Raised by every reading, so a slow earlier one is dropped.
	private var readings = 0

	init(project: Project) {
		self.project = project
		super.init()
		project.onTrustChange.append { [weak self] in self?.reload() }
	}

	/// The settings of a project in Restricted Mode are not read.
	var choice: Choice {
		guard let project, project.isTrusted, let stored = (try? SettingsStoreFile.local(project.url).read())?[Self.key] as? [String: Any] else { return .automatic }
		if let folder = stored["folder"] as? String { return .folder(folder) }
		return stored["off"] as? Bool == true ? .off : .automatic
	}

	func choose(_ choice: Choice) throws {
		guard let project else { return }
		let stored: [String: Any] = switch choice {
		case .automatic: [:]
		case .off: ["off": true]
		case .folder(let path): ["folder": path]
		}
		try SettingsStoreFile.local(project.url).write(stored, for: Self.key)
		reload()
	}

	/// False once it is known that there are none.
	var mayExist: Bool { !isRead || schema != nil }

	/// For questions about rows, nil until the files are read. The editor never waits for them.
	var database: PHPDatabase? {
		if !isRead { _ = start() }
		return rows
	}

	func read() async -> MigrationSchema? { isRead ? schema : await start().value }

	private func start() -> Task<MigrationSchema?, Never> {
		if let reading { return reading }
		guard let project else { return Task { nil } }
		readings += 1
		let number = readings, choice = choice, paths = project.paths, root = project.url
		let task = Task { [weak self] () -> MigrationSchema? in
			await withCheckedContinuation { done in paths.whenReady { done.resume() } }
			let (found, rows) = await Task.detached(priority: .userInitiated) {
				let found = choice == .off ? nil : Self.read(choice, paths, root)
				return (found, found.map { PHPDatabase($0.structures, dialect: $0.dialect) })
			}.value
			guard let self else { return found }
			// Files changed meanwhile, so the later reading answers.
			guard number == readings else { return await read() }
			(schema, self.rows, isRead, reading) = (found, rows, true, nil)
			return found
		}
		reading = task
		return task
	}

	nonisolated private static func read(_ choice: Choice, _ paths: PathIndex, _ root: URL) -> MigrationSchema? {
		func text(_ path: String) -> String? {
			guard paths.resolvesInside(path) else { return nil }
			return BoundedRead.data(root.appendingPathComponent(path), limit: maxFile).map { String(decoding: $0, as: UTF8.self) }
		}
		var folder = ""
		if case .folder(let path) = choice {
			folder = path
		} else {
			guard let found = MigrationSchema.folder(in: paths.trackedFiles(), creates: {
				text($0)?.range(of: #"\bcreate\s+table\b"#, options: [.regularExpression, .caseInsensitive]) != nil
			}) else { return nil }
			folder = found
		}
		let names = (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(folder).path)) ?? []
		var files: [(path: String, text: String)] = [], size = 0, isWhole = true
		for path in MigrationSchema.files(of: folder, in: names.map { folder.isEmpty ? $0 : folder + "/" + $0 }) {
			guard size < MigrationSchema.maxBytes, let text = text(path) else { isWhole = false; continue }
			size += text.utf8.count
			files.append((path, text))
		}
		let found = MigrationSchema(folder: folder, files: files, isWhole: isWhole)
		return found.tables.isEmpty ? nil : found
	}

	/// Reads the files anew when one of them may have changed.
	func filesChanged(_ changed: [String]) {
		guard isRead || reading != nil, let project else { return }
		let folder = schema.map { project.url.appendingPathComponent($0.folder).path }
		if changed.contains(where: { $0.lowercased().hasSuffix(".sql") || folder?.hasPrefix($0 + "/") == true || $0 == folder }) { reload() }
	}

	private func reload() {
		guard isRead || reading != nil else { return }
		let old = schema
		(isRead, reading) = (false, nil)
		Task { [weak self] in
			guard await self?.start().value != old, let self else { return }
			project?.checkSQL()
			project?.diagramWindow?.migrationsChanged()
			project?.comparisonWindow?.migrationsChanged()
		}
	}

	func isMigration(_ url: URL) -> Bool {
		guard let project else { return false }
		return schema.map { url.deletingLastPathComponent().standardizedFileURL.path == project.url.appendingPathComponent($0.folder).standardizedFileURL.path } ?? false
	}

	/// Opens the place where a table is created or a column got its last definition.
	func show(_ table: SchemaTable, column: String? = nil, from window: DocumentWindow?) {
		if let place = schema?.place(of: table, column: column) { show(place, from: window) }
	}

	func show(_ index: TableStructure.Index, of table: SchemaTable, from window: DocumentWindow?) {
		if let place = schema?.place(of: index, in: table) { show(place, from: window) }
	}

	private func show(_ place: MigrationSchema.Place, from window: DocumentWindow?) {
		guard let project else { return }
		window?.recordJump()
		(NSApp.delegate as? AppDelegate)?.open(project.url.appendingPathComponent(place.path), range: place.range.lowerBound..<place.range.lowerBound, from: project)
	}
}

extension ProjectMigrations: NSOpenSavePanelDelegate {
	func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
		guard let project else { return false }
		return url.standardizedFileURL.path == project.url.standardizedFileURL.path || project.contains(url)
	}

	func chooseFolder(in window: NSWindow) {
		guard let project else { return }
		let open = NSOpenPanel()
		open.canChooseFiles = false
		open.canChooseDirectories = true
		open.directoryURL = project.url.appendingPathComponent(schema?.folder ?? "")
		open.delegate = self
		open.beginSheetModal(for: window) { [weak self] response in
			guard response == .OK, let url = open.url, let self else { return }
			MainActor.assumeIsolated {
				guard self.panel(open, shouldEnable: url) else { return NSSound.beep() }
				let path = String(url.standardizedFileURL.path.dropFirst(project.url.standardizedFileURL.path.count).drop { $0 == "/" })
				self.apply(.folder(path), in: window)
			}
		}
	}

	func apply(_ choice: Choice, in window: NSWindow) {
		do { try choose(choice) } catch { NSAlert(error: error).beginSheetModal(for: window) }
	}
}

extension DocumentWindow {
	@objc func detectMigrations(_ sender: Any?) { project?.migrations.apply(.automatic, in: shell.window) }

	@objc func chooseMigrations(_ sender: Any?) { project?.migrations.chooseFolder(in: shell.window) }

	@objc func ignoreMigrations(_ sender: Any?) { project?.migrations.apply(.off, in: shell.window) }

	func validateMigrations(_ item: NSMenuItem) -> Bool {
		guard let project else { return false }
		let migrations = project.migrations, choice = migrations.choice
		var isOn = false
		switch item.action {
		case #selector(detectMigrations(_:)): isOn = choice == .automatic
		case #selector(ignoreMigrations(_:)): isOn = choice == .off
		default: if case .folder = choice { isOn = true }
		}
		item.state = isOn ? .on : .off
		item.toolTip = isOn ? migrations.schema?.folder : nil
		return project.isTrusted
	}
}
