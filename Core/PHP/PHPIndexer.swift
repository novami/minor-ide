import Foundation

/// Keeps a `PHPIndex` of one project current: the project's own PHP files (not ignored by Git)
/// and what Composer autoloads. Works on a background queue; reads files, runs nothing.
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
	// Used on `queue` only.
	private var autoload = PHPAutoload()
	private var stamps: [String: Stamp] = [:]
	private var syncPending = false

	public init(paths: PathIndex) {
		self.paths = paths
	}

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

	/// Gives the PHP files of the project itself, without packages.
	public func ownFiles(_ body: @escaping @Sendable ([String]) -> Void) {
		whenIdle { [self] in body(paths.trackedFiles().filter(isOwn)) }
	}

	/// Adds the built-in declarations, listed under the stub file's absolute path.
	public func addStubs(_ file: URL) {
		queue.async { [self] in
			guard !isStopped, let data = try? Data(contentsOf: file) else { return }
			index.update(file.path, source: [UInt8](data))
		}
	}

	public func stop() {
		lock.withLock { stopped = true }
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
	}

	/// A PHP file of the project itself; installed packages are chosen by the autoload.
	private func isOwn(_ path: String) -> Bool {
		PHPAutoload.isPHP(path) && !(autoload.hasPackages && path.hasPrefix(autoload.vendor + "/"))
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
				// New or renamed folders; build output in ignored ones does not matter.
				if autoload.touches(path) || !paths.isIgnored(folder: path) { needsSync = true }
			} else if autoload.covers(path) || isOwn(path) && paths.isTracked(path) {
				load(path)
			} else {
				forget(path)
			}
		}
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
		guard let data = FileManager.default.contents(atPath: file) else { return forget(path) }
		stamps[path] = stamp
		index.update(path, source: [UInt8](data))
	}

	private func forget(_ path: String) {
		guard stamps.removeValue(forKey: path) != nil else { return }
		index.remove(path)
	}

	/// A removed file, or a removed folder with everything below it.
	private func removeTree(_ path: String) {
		if stamps[path] != nil { return forget(path) }
		let prefix = path + "/"
		for file in stamps.keys.filter({ $0.hasPrefix(prefix) }) { forget(file) }
	}

	/// PHP files below an autoload folder. The folder may be a link (a path repository);
	/// links to folders inside it are not followed.
	private func walk(_ folder: String, into found: inout Set<String>) {
		var stack = [folder]
		while let current = stack.popLast(), found.count < Self.maxFiles, !isStopped {
			guard let dir = opendir(paths.root.path + "/" + current) else { continue }
			defer { closedir(dir) }
			while let entry = readdir(dir) {
				let name = withUnsafePointer(to: entry.pointee.d_name) {
					$0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
				}
				if name == "." || name == ".." || name == "node_modules" || ExclusionPolicy.neverRead(name) { continue }
				let child = current + "/" + name
				if entry.pointee.d_type == DT_DIR {
					stack.append(child)
				} else if autoload.covers(child) {
					found.insert(child)
				}
			}
		}
	}
}
