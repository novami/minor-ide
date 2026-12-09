import Foundation

/// Keeps a `PHPIndex` of one project current: the project's own PHP files (not ignored by Git)
/// and what Composer autoloads. Works on a background queue. Reads files, runs nothing.
nonisolated public final class PHPIndexer: @unchecked Sendable {
	/// Bigger files are generated data, not code worth completing.
	static let maxFileSize = 2 << 20
	static let maxFiles = 100_000

	private struct Stamp: Equatable {
		let seconds: Int
		let nanoseconds: Int
		let size: Int64
	}

	public let index = PHPIndex()
	private let paths: PathIndex
	private let queue = DispatchQueue(label: "MinorIDE.PHPIndexer", qos: .utility)
	private let lock = NSLock()
	private var stopped = false
	private var observer: (@Sendable () -> Void)?
	private var synced = false
	private var hasStubs = false
	// Used on `queue` only.
	private var stubsPath: String?
	private var autoload = PHPAutoload()
	private var stamps: [String: Stamp] = [:]
	private var syncPending = false
	private var changedIndex = false

	public init(paths: PathIndex) {
		self.paths = paths
	}

	/// Called on the indexer's queue after what the index knows changed.
	public func observe(_ body: @escaping @Sendable () -> Void) {
		lock.withLock { observer = body }
	}

	/// The project, its packages and PHP's built-ins are all read, so a name the index does
	/// not know is declared nowhere.
	public var knowsAllNames: Bool { lock.withLock { synced && hasStubs } }

	public func start() {
		whenIdle { [self] in sync() }
	}

	/// Applies changed absolute paths. Call after `PathIndex.update` with the same paths.
	public func changed(_ absolute: [String]) {
		whenIdle { [self] in apply(absolute) }
	}

	/// Calls `body` on the indexer's queue after the work requested so far (a full read that
	/// a change asks for comes after it).
	public func whenIdle(_ body: @escaping @Sendable () -> Void) {
		paths.whenReady { [queue] in queue.async(execute: body) }
	}

	/// Adds the built-in declarations, listed under the stub file's absolute path, in place of
	/// those added before.
	public func addStubs(_ file: URL) {
		queue.async { [self] in
			guard !isStopped, let data = try? Data(contentsOf: file) else { return }
			if let stubsPath, stubsPath != file.path { index.remove(stubsPath) }
			stubsPath = file.path
			index.update(file.path, source: [UInt8](data))
			lock.withLock { hasStubs = true }
			changedIndex = true
			notify()
		}
	}

	public func stop() {
		lock.withLock { stopped = true }
	}

	/// Gives the files of the project itself that may name its PHP declarations: PHP, NEON
	/// and Latte.
	public func referencingFiles(_ body: @escaping @Sendable ([String]) -> Void) {
		whenIdle { [self] in
			body(paths.trackedFiles().filter {
				isOwn($0) || (PHPReading.isNEON($0) || PHPReading.isLatte($0)) && !isInstalled($0)
			})
		}
	}

	/// Gives the PHP files and Latte templates of the project itself.
	public func templatesAndCode(_ body: @escaping @Sendable ([String]) -> Void) {
		whenIdle { [self] in
			body(paths.trackedFiles().filter { isOwn($0) || $0.hasSuffix(".latte") && !isInstalled($0) })
		}
	}

	private var isStopped: Bool { lock.withLock { stopped } }

	/// Reads the manifests again, parses new and modified files and forgets the rest.
	private func sync() {
		autoload = PHPAutoload(root: paths.root)
		var wanted = Set(paths.trackedFiles().filter(isOwn))
		for file in autoload.files { wanted.insert(file) }
		for folder in autoload.folders { walk(folder, into: &wanted) }
		for path in stamps.keys.filter({ !wanted.contains($0) }) { forget(path) }
		// Sorted, so a cut-off project always loses the same files.
		for path in wanted.sorted() {
			if isStopped { return }
			autoreleasepool { load(path) }
		}
		let first = lock.withLock {
			defer { synced = true }
			return !synced
		}
		if first { changedIndex = true }
		notify()
	}

	private func notify() {
		guard changedIndex else { return }
		changedIndex = false
		lock.withLock { observer }?()
	}

	/// A PHP file of the project itself. Installed packages are chosen by the autoload.
	private func isOwn(_ path: String) -> Bool {
		PHPAutoload.isPHP(path) && !isInstalled(path)
	}

	private func isInstalled(_ path: String) -> Bool {
		autoload.hasPackages && path.hasPrefix(autoload.vendor + "/")
	}

	private func apply(_ absolute: [String]) {
		var needsSync = false
		for changed in absolute {
			if isStopped { return }
			guard let path = paths.relative(changed), !path.isEmpty,
			      !path.split(separator: "/").contains(where: { ExclusionPolicy.neverRead(String($0)) }) else { continue }
			if path == "composer.json" || path == autoload.installedManifest || path.hasSuffix(".gitignore") {
				needsSync = true
				continue
			}
			var info = stat()
			if stat(changed, &info) != 0 {
				removeTree(path)
			} else if info.st_mode & S_IFMT == S_IFDIR {
				// New or renamed folders. Build output in ignored ones does not matter.
				if autoload.touches(path) || !paths.isIgnored(folder: path) { needsSync = true }
			} else if autoload.covers(path) || isOwn(path) && paths.isTracked(path) {
				load(path)
			} else {
				forget(path)
			}
		}
		notify()
		guard needsSync, !syncPending else { return }
		syncPending = true
		// Behind the changes already queued, so a burst reads the project once.
		queue.async { [self] in
			syncPending = false
			sync()
		}
	}

	private func load(_ path: String) {
		let file = paths.root.path + "/" + path
		var info = stat()
		guard stat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= Self.maxFileSize else {
			return forget(path)
		}
		let stamp = Stamp(seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec, size: info.st_size)
		guard stamps[path] != stamp, stamps[path] != nil || stamps.count < Self.maxFiles else { return }
		// Not `FileManager.contents`: a file swapped for a FIFO since the `stat` above would block the queue for good.
		guard let data = BoundedRead.data(URL(fileURLWithPath: file), limit: Self.maxFileSize) else { return forget(path) }
		stamps[path] = stamp
		index.update(path, source: [UInt8](data))
		changedIndex = true
	}

	private func forget(_ path: String) {
		guard stamps.removeValue(forKey: path) != nil else { return }
		index.remove(path)
		changedIndex = true
	}

	/// A removed file, or a removed folder with everything below it.
	private func removeTree(_ path: String) {
		if stamps[path] != nil { return forget(path) }
		let prefix = path + "/"
		for file in stamps.keys.filter({ $0.hasPrefix(prefix) }) { forget(file) }
	}

	/// PHP files below an autoload folder. The folder may be a link (a path repository).
	/// Links to folders inside it are not followed.
	private func walk(_ folder: String, into found: inout Set<String>) {
		var stack = [folder]
		while let current = stack.popLast(), found.count < Self.maxFiles, !isStopped {
			for entry in DirectoryReader.entries(paths.root.path + "/" + current) where entry.name != "node_modules" {
				let child = current + "/" + entry.name
				if entry.isFolder {
					stack.append(child)
				} else if autoload.covers(child) {
					found.insert(child)
				}
			}
		}
	}
}
