import Foundation

/// All file paths of a project in memory (relative to the root), for opening a file by name.
/// Built on a background queue, then kept current from file system events. Searching is
/// synchronous and thread-safe. Call it off the main thread.
///
/// Files ignored by Git and packages of Composer stay findable but rank lower. Ignored hidden
/// folders (`.build`, `.idea`), `node_modules` and folders the user excluded are not read at all.
nonisolated public final class PathIndex: @unchecked Sendable {
	public struct Match: Sendable, Equatable {
		public let path: String
		public let score: Int
	}

	struct Entry: Sendable {
		let fuzzy: FuzzyPath
		/// Out of the search of text.
		let ignored: Bool
	}

	public let root: URL
	/// Projects bigger than this are cut off (a home folder opened by mistake).
	public static let limit = 300_000
	/// Score taken from files ignored by Git.
	static let ignoredPenalty = 40

	private let lock = NSLock()
	private var paths: [String: Entry] = [:]
	private var snapshot: [Entry]?
	private var ready = false
	private var waiting: [@Sendable () -> Void] = []
	private let queue = DispatchQueue(label: "MinorIDE.PathIndex", qos: .userInitiated)
	private var currentScope: SearchScope

	public init(root: URL, folders: SearchFolders = SearchFolders()) {
		self.root = root.standardizedFileURL
		currentScope = SearchScope(root: self.root, folders: folders)
	}

	/// What is searched, by the choices made last.
	public var scope: SearchScope { lock.withLock { currentScope } }

	/// Takes other choices of folders and reads the tree again.
	public func choose(_ folders: SearchFolders) {
		lock.withLock { currentScope.folders = folders }
		build()
	}

	public var isReady: Bool { lock.withLock { ready } }
	public var count: Int { lock.withLock { paths.count } }

	/// Reads the whole tree in the background.
	public func build() {
		queue.async { [self] in read() }
	}

	/// On `queue` only.
	private func read() {
		let library = PHPAutoload.installedFolder(in: root)
		let scope = lock.withLock {
			currentScope.library = library
			return currentScope
		}
		scope.ignore.reset()
		var found: [String: Entry] = [:]
		walk("", .searched, scope) { found[$0.fuzzy.path] = $0 }
		let callbacks = lock.withLock {
			paths = found
			snapshot = nil
			ready = true
			defer { waiting = [] }
			return waiting
		}
		callbacks.forEach { $0() }
	}

	/// Whether packages were installed for the first time or removed.
	private func movesLibrary(_ absolute: [String], _ library: String?) -> Bool {
		let touched = absolute.contains { path in
			guard let rel = relative(path) else { return false }
			return rel == "composer.json" || rel == library || rel == "vendor" || rel.hasSuffix("/composer/installed.json")
		}
		return touched && PHPAutoload.installedFolder(in: root) != library
	}

	/// Calls `body` (on a background queue) once the first build and pending updates finished.
	public func whenReady(_ body: @escaping @Sendable () -> Void) {
		let now = lock.withLock {
			if ready { return true }
			waiting.append(body)
			return false
		}
		if now { queue.async(execute: body) }
	}

	/// Applies changed absolute paths (FSEvents): added files, removed files or folders,
	/// new or renamed folders (read again). A changed `.gitignore` rebuilds everything.
	public func update(changed absolute: [String]) {
		// The project folder itself stands for changes the system lost count of.
		if absolute.contains(where: { $0.hasSuffix("/.gitignore") || relative($0)?.isEmpty == true }) { return build() }
		queue.async { [self] in
			let scope = scope
			if movesLibrary(absolute, scope.library) { return read() }
			let fm = FileManager.default
			var present: [(path: String, isFolder: Bool)] = []
			/// What is gone or read again. A checkout brings thousands of paths, so the index is
			/// searched for the content of folders once for all of them.
			var dropped: Set<String> = [], folders: Set<String> = []
			for path in absolute {
				guard let rel = relative(path), !rel.isEmpty, !isHidden(rel) else { continue }
				var isDir: ObjCBool = false
				let exists = fm.fileExists(atPath: path, isDirectory: &isDir)
				dropped.insert(rel)
				if !exists || isDir.boolValue { folders.insert(rel) }
				if exists { present.append((rel, isDir.boolValue)) }
			}
			lock.withLock {
				// A known file has nothing below it.
				let searched = Set(folders.lazy.filter { self.paths[$0] == nil }.map { $0[...] })
				if !searched.isEmpty { dropped.formUnion(paths.keys.filter { Self.isInside($0, searched) }) }
				for rel in dropped { paths[rel] = nil }
				snapshot = nil
			}
			for (rel, isFolder) in present {
				let reach = scope.reach(of: rel, isDirectory: isFolder)
				guard reach != .skipped || isFolder && scope.folders.includesBelow(rel) else { continue }
				if isFolder {
					var found: [String: Entry] = [:]
					walk(rel, reach, scope) { found[$0.fuzzy.path] = $0 }
					lock.withLock {
						paths.merge(found) { a, _ in a }
						snapshot = nil
					}
				} else {
					lock.withLock {
						if paths.count < Self.limit { paths[rel] = Entry(fuzzy: FuzzyPath(rel), ignored: !reach.isSearched) }
						snapshot = nil
					}
				}
			}
		}
	}

	/// Whether `path` lies in one of `folders`, at any depth.
	static func isInside(_ path: String, _ folders: Set<Substring>) -> Bool {
		var end = path.startIndex
		while let slash = path[end...].firstIndex(of: "/") {
			if folders.contains(path[..<slash]) { return true }
			end = path.index(after: slash)
		}
		return false
	}

	/// Best matches for `query`, best first. `recent` are relative paths of recently used files,
	/// most recent first: they rank higher, and alone fill the result for an empty query.
	public func search(_ query: String, recent: [String] = [], limit: Int = 100) -> [Match] {
		let q = FuzzyQuery(query)
		let list = lock.withLock {
			let current = snapshot ?? Array(paths.values)
			snapshot = current
			return current
		}
		if q.isEmpty {
			let known = lock.withLock { Set(recent.filter { paths[$0] != nil }) }
			return recent.filter(known.contains).prefix(limit).map { Match(path: $0, score: 0) }
		}
		let rank = Dictionary(recent.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
		// Chunks in parallel, each with its own scoring rows.
		let chunk = 2048, chunks = (list.count + chunk - 1) / chunk
		nonisolated(unsafe) let parts = UnsafeMutableBufferPointer<[Match]>.allocate(capacity: max(chunks, 1))
		parts.initialize(repeating: [])
		defer {
			parts.deinitialize()
			parts.deallocate()
		}
		DispatchQueue.concurrentPerform(iterations: chunks) { c in
			var scratch = FuzzyQuery.Scratch()
			var found: [Match] = []
			for e in list[(c * chunk)..<min(list.count, (c + 1) * chunk)] {
				guard var s = q.score(e.fuzzy, &scratch) else { continue }
				if let r = rank[e.fuzzy.path] { s += max(4, 24 - 2 * r) }
				if e.ignored { s -= Self.ignoredPenalty }
				found.append(Match(path: e.fuzzy.path, score: s))
			}
			parts[c] = found
		}
		var matches = parts.flatMap { $0 }
		matches.sort { a, b in
			if a.score != b.score { return a.score > b.score }
			if a.path.utf8.count != b.path.utf8.count { return a.path.utf8.count < b.path.utf8.count }
			return a.path < b.path
		}
		return Array(matches.prefix(limit))
	}

	/// Files that are searched (relative paths), so not those ignored by Git.
	public func trackedFiles() -> [String] {
		lock.withLock { paths.compactMap { $0.value.ignored ? nil : $0.key } }
	}

	/// Whether a file is known and searched.
	public func isTracked(_ path: String) -> Bool {
		lock.withLock { paths[path]?.ignored == false }
	}

	public func isIgnored(folder: String) -> Bool {
		!scope.reach(of: folder, isDirectory: true).isSearched
	}

	/// Matched byte offsets in `path` for highlighting.
	public static func positions(of query: String, in path: String) -> [Int] {
		FuzzyQuery(query).positions(FuzzyPath(path))
	}

	/// Whether the file at `relative` really lies in the project, not behind a link out of it.
	public func resolvesInside(_ relative: String) -> Bool {
		let target = root.appendingPathComponent(relative).resolvingSymlinksInPath().path
		return target.hasPrefix(root.resolvingSymlinksInPath().path + "/")
	}

	/// Whether a file not there yet would be created in the project: the deepest part of its
	/// path that exists does not lead out. A link to nowhere counts as leading out.
	public func canCreateInside(_ relative: String) -> Bool {
		var existing = relative
		var info = stat()
		while !existing.isEmpty, lstat(root.path + "/" + existing, &info) != 0 {
			existing = (existing as NSString).deletingLastPathComponent
		}
		guard !existing.isEmpty else { return true }
		guard let target = realpath(root.path + "/" + existing, nil), let base = realpath(root.path, nil) else { return false }
		defer {
			free(target)
			free(base)
		}
		let folder = String(cString: base)
		return String(cString: target) == folder || String(cString: target).hasPrefix(folder + "/")
	}

	public func relative(_ absolute: String) -> String? {
		let base = root.path
		if absolute == base { return "" }
		guard absolute.hasPrefix(base + "/") else { return nil }
		return String(absolute.dropFirst(base.count + 1))
	}

	private func isHidden(_ rel: String) -> Bool {
		rel.split(separator: "/").contains { ExclusionPolicy.neverRead(String($0)) }
	}

	/// Reads the folder `rel` recursively.
	private func walk(_ rel: String, _ reach: SearchScope.Reach, _ scope: SearchScope, _ add: (Entry) -> Void) {
		var count = 0
		var stack = [(rel, reach)]
		let base = root.path
		while let (folder, folderReach) = stack.popLast() {
			for entry in DirectoryReader.entries(folder.isEmpty ? base : base + "/" + folder) {
				let child = folder.isEmpty ? entry.name : folder + "/" + entry.name
				let reach = scope.reach(of: child, isDirectory: entry.isFolder, in: folderReach)
				if entry.isFolder {
					if reach != .skipped || scope.folders.includesBelow(child) { stack.append((child, reach)) }
				} else if reach != .skipped {
					add(Entry(fuzzy: FuzzyPath(child), ignored: !reach.isSearched))
					count += 1
					if count >= Self.limit { return }
				}
			}
		}
	}
}
