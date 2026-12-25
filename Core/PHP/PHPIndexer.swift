import Foundation
import Synchronization

/// Keeps a `PHPIndex` of one project current: the project's own PHP files (those searched)
/// and what Composer autoloads. Works on a background queue. Reads files, runs nothing.
nonisolated public final class PHPIndexer: @unchecked Sendable {
	/// Bigger files are generated data, not code worth completing.
	static let maxFileSize = 2 << 20
	static let maxFiles = 100_000
	/// Files parsed at once while the whole project is read. The other cores stay free for typing.
	static let parsers = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount / 2))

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
	/// The user excluded a folder with PHP files that nothing else reads.
	private var hidesFiles = false
	// Used on `queue` only.
	private var stubsPath: String?
	/// The listed path of the built-in declarations.
	public var builtInPath: String? { lock.withLock { knownStubs } }
	private var knownStubs: String?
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
	public var knowsAllNames: Bool { lock.withLock { synced && hasStubs && !hidesFiles } }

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
			lock.withLock { (hasStubs, knownStubs) = (true, file.path) }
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
			body(paths.trackedFiles().filter { isOwn($0) || ($0.hasSuffix(".latte") || PHPReading.isNEON($0)) && !isInstalled($0) })
		}
	}

	/// Gives the scripts, styles and pages of the project itself that someone wrote.
	func pages(_ body: @escaping @Sendable ([String]) -> Void) {
		whenIdle { [self] in
			body(paths.trackedFiles().filter { path in
				path.lastIndex(of: ".").map { LattePages.extensions.contains(path[path.index(after: $0)...].lowercased()) } == true
					&& !path.contains(".min.") && !path.hasPrefix(".") && !path.contains("/.") && !isInstalled(path)
			}.sorted())
		}
	}

	/// Gives the PHP files and templates of the project itself, and its Go and SQL files.
	func filesNamingTables(_ body: @escaping @Sendable (_ code: [String], _ others: [String]) -> Void) {
		whenIdle { [self] in
			let files = paths.trackedFiles().filter { !isInstalled($0) }.sorted()
			body(files.filter { isOwn($0) || PHPReading.isLatte($0) }, files.filter { $0.lowercased().hasSuffix(".sql") || $0.hasSuffix(".go") && !$0.split(separator: "/").contains("vendor") })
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
		load(wanted.sorted())
		if isStopped { return }
		let hides = paths.scope.folders.excluded.contains(where: hidesFiles(in:))
		let first = lock.withLock {
			defer { (synced, hidesFiles) = (true, hides) }
			return !synced || hidesFiles != hides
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
		var gone: Set<Substring> = []
		for changed in absolute {
			if isStopped { return }
			guard let path = paths.relative(changed) else { continue }
			// The project folder itself stands for changes the system lost count of.
			if path.isEmpty { needsSync = true }
			guard !path.isEmpty, !path.split(separator: "/").contains(where: { ExclusionPolicy.neverRead(String($0)) }) else { continue }
			if path == "composer.json" || path == autoload.installedManifest || path.hasSuffix(".gitignore") {
				needsSync = true
				continue
			}
			var info = stat()
			if stat(changed, &info) != 0 {
				if stamps[path] != nil { forget(path) } else { gone.insert(path[...]) }
			} else if info.st_mode & S_IFMT == S_IFDIR {
				// New or renamed folders. Build output in ignored ones does not matter.
				if autoload.touches(path) || !paths.isIgnored(folder: path) { needsSync = true }
			} else if autoload.covers(path) || isOwn(path) && paths.isTracked(path) {
				load(path)
			} else {
				forget(path)
			}
		}
		// Removed folders with everything below them, in one pass.
		if !gone.isEmpty { for file in stamps.keys.filter({ PathIndex.isInside($0, gone) }) { forget(file) } }
		notify()
		guard needsSync, !syncPending else { return }
		syncPending = true
		// Behind the changes already queued, so a burst reads the project once.
		queue.async { [self] in
			syncPending = false
			sync()
		}
	}

	private func load(_ path: String) { load([path]) }

	/// Parses those of `list` that are new or modified, several at once.
	private func load(_ list: [String]) {
		var changed: [(path: String, stamp: Stamp)] = []
		var known = stamps.count
		for path in list {
			if isStopped { return }
			guard let stamp = stamp(of: path) else {
				if stamps[path] != nil { known -= 1 }
				forget(path)
				continue
			}
			guard stamps[path] != stamp else { continue }
			if stamps[path] == nil {
				guard known < Self.maxFiles else { continue }
				known += 1
			}
			changed.append((path, stamp))
		}
		let work = changed, unread = Mutex<Set<String>>([]), next = Mutex(0)
		DispatchQueue.concurrentPerform(iterations: min(Self.parsers, work.count)) { _ in
			while !isStopped {
				let i = next.withLock { next in
					defer { next += 1 }
					return next
				}
				guard i < work.count else { return }
				autoreleasepool {
					let file = URL(fileURLWithPath: paths.root.path + "/" + work[i].path)
					// Not `FileManager.contents`: a file swapped for a FIFO since its `stat` would block the queue for good.
					if let data = BoundedRead.data(file, limit: Self.maxFileSize) {
						index.update(work[i].path, source: [UInt8](data))
					} else {
						unread.withLock { _ = $0.insert(work[i].path) }
					}
				}
			}
		}
		if isStopped { return }
		let failed = unread.withLock { $0 }
		for (path, stamp) in work {
			if failed.contains(path) {
				forget(path)
			} else {
				stamps[path] = stamp
				changedIndex = true
			}
		}
	}

	/// nil for what is not read: no regular file, or one too big.
	private func stamp(of path: String) -> Stamp? {
		var info = stat()
		guard stat(paths.root.path + "/" + path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
		      info.st_size <= Self.maxFileSize else { return nil }
		return Stamp(seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec, size: info.st_size)
	}

	/// Whether an excluded folder has a PHP file that is not read, so its names are not known.
	/// One too big to look through is taken as having it.
	private func hidesFiles(in folder: String) -> Bool {
		var stack = [folder], seen = 0
		while let current = stack.popLast(), !isStopped {
			for entry in DirectoryReader.entries(paths.root.path + "/" + current) where entry.name != "node_modules" {
				let child = current + "/" + entry.name
				seen += 1
				if seen > Self.maxFiles { return true }
				if entry.isFolder {
					stack.append(child)
				} else if isOwn(child), stamps[child] == nil {
					return true
				}
			}
		}
		return false
	}

	private func forget(_ path: String) {
		guard stamps.removeValue(forKey: path) != nil else { return }
		index.remove(path)
		changedIndex = true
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
