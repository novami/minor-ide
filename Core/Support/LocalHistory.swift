import CryptoKit
import Foundation

/// Copies of files taken when they are saved (File › Local History), kept outside projects
/// until all of them take more than the limit in Settings (named versions for good). One folder per file path (SHA-256 of the path, the path itself in
/// `path`), one file per version named by its time in milliseconds. Only the user can read
/// them: saved files may hold secrets.
nonisolated public struct LocalHistory: Sendable {
	public struct Version: Sendable, Equatable {
		public let date: Date
		public let url: URL
		public let size: Int
		/// A name given by the user. Named versions are never removed.
		public let label: String?
	}

	static let maxLabelLength = 200
	/// Larger files are not copied (the same limit as the simplified editor mode).
	public static let maxFileSize = 5 * 1024 * 1024

	public let root: URL

	public init(root: URL = LocalHistory.defaultRoot) { self.root = root }

	public static var defaultRoot: URL {
		AppData.folder.appendingPathComponent("History")
	}

	private func folder(for path: String) -> URL {
		let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
		return root.appendingPathComponent(digest)
	}

	/// Stores `data` as a version of `path`, unless it is too large or equals the newest one.
	public func record(_ data: Data, for path: String, date: Date = Date()) throws {
		guard data.count <= Self.maxFileSize else { return }
		let fm = FileManager.default
		let dir = folder(for: path)
		if let newest = Self.times(in: dir).max(), (try? Data(contentsOf: dir.appendingPathComponent("\(newest).snap"))) == data { return }
		try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
		try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
		let pathFile = dir.appendingPathComponent("path")
		if !fm.fileExists(atPath: pathFile.path) { try Data(path.utf8).write(to: pathFile) }
		var millis = Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
		while fm.fileExists(atPath: dir.appendingPathComponent("\(millis).snap").path) { millis += 1 }
		let file = dir.appendingPathComponent("\(millis).snap")
		guard fm.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
			throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: file.path])
		}
	}

	/// Times of the versions in a folder. A file may have thousands of them, so only their names are read.
	private static func times(in dir: URL) -> [Int64] {
		((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).compactMap { $0.hasSuffix(".snap") ? Int64($0.dropLast(5)) : nil }
	}

	public func hasVersions(of path: String) -> Bool { !Self.times(in: folder(for: path)).isEmpty }

	/// Versions of `path`, newest first.
	public func versions(of path: String) -> [Version] {
		let dir = folder(for: path)
		let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
		let named = Set(names.filter { $0.hasSuffix(".label") }.map { $0.dropLast(6) })
		return names.compactMap { name in
			guard name.hasSuffix(".snap"), let millis = Int64(name.dropLast(5)) else { return nil }
			return Self.version(millis, in: dir, isNamed: named.contains(name.dropLast(5)))
		}.sorted { $0.date > $1.date }
	}

	private static func version(_ millis: Int64, in dir: URL, isNamed: Bool) -> Version {
		let url = dir.appendingPathComponent("\(millis).snap", isDirectory: false)
		var info = stat()
		let size = lstat(url.path, &info) == 0 ? Int(info.st_size) : 0
		let label = !isNamed ? nil : (try? String(contentsOf: labelURL(url), encoding: .utf8)).flatMap { $0.isEmpty ? nil : $0 }
		return Version(date: Date(timeIntervalSince1970: Double(millis) / 1000), url: url, size: size, label: label)
	}

	private static func labelURL(_ version: URL) -> URL { version.deletingPathExtension().appendingPathExtension("label") }

	/// Names a version (nil or blank removes the name).
	public func setLabel(_ label: String?, for version: Version) {
		let text = String((label ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxLabelLength))
		let url = Self.labelURL(version.url)
		if text.isEmpty {
			try? FileManager.default.removeItem(at: url)
		} else {
			FileManager.default.createFile(atPath: url.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600])
		}
	}

	/// Files under `folder` that have versions but are gone from disk, with their newest
	/// version, by path.
	public func deletedFiles(under folder: URL, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> [(path: String, newest: Version)] {
		let prefix = folder.standardizedFileURL.path + "/"
		var found: [(String, Version)] = []
		for dir in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
			guard let path = try? String(contentsOf: dir.appendingPathComponent("path"), encoding: .utf8),
			      path.hasPrefix(prefix), !exists(path), let newest = Self.times(in: dir).max() else { continue }
			found.append((path, Self.version(newest, in: dir, isNamed: true)))
		}
		return found.sorted { $0.0 < $1.0 }
	}

	/// Megabytes for all versions and changes of several files together, unless settings.json says otherwise.
	public static let defaultLimit = 1024

	/// What the whole history takes on the disk, in bytes.
	public func size() -> Int {
		var total = 0
		forEachFile { _, size, _ in total += size }
		return total
	}

	private func forEachFile(_ body: (_ url: URL, _ size: Int, _ changed: Date) -> Void) {
		let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .contentModificationDateKey, .isRegularFileKey]
		guard let all = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys)) else { return }
		// There may be hundreds of thousands, which must not stay in memory until the end.
		while autoreleasepool(invoking: {
			guard let url = all.nextObject() as? URL else { return false }
			if let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true {
				body(url, values.totalFileAllocatedSize ?? 0, values.contentModificationDate ?? .distantPast)
			}
			return true
		}) {}
	}

	/// Removes the oldest versions and changes of several files until the rest takes at most `limit` bytes.
	/// Named versions count, but always stay.
	public func trim(to limit: Int, now: Date = Date()) {
		let fm = FileManager.default
		var total = 0, left: [URL] = []
		forEachFile { url, size, changed in
			// Left by a launch that ended while it was writing.
			if url.pathExtension == "part", changed < now.addingTimeInterval(-3600) { left.append(url) } else { total += size }
		}
		for url in left { try? fm.removeItem(at: url) }
		guard total > limit else { return }
		// Only the ends of the paths, for the memory.
		var removable: [(path: String, date: Double, size: Int)] = [], named: Set<String> = []
		forEachFile { url, size, changed in
			let path = url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent, stem = (path as NSString).deletingPathExtension
			switch url.pathExtension {
			case "snap":
				if let millis = Double((stem as NSString).lastPathComponent) { removable.append((path, millis / 1000, size)) }
			case "label": named.insert(stem + ".snap")
			case "json": removable.append((path, changed.timeIntervalSince1970, size))
			default: break
			}
		}
		var folders: Set<String> = []
		for item in removable.sorted(by: { $0.date < $1.date }) where total > limit && !named.contains(item.path) {
			guard (try? fm.removeItem(at: root.appendingPathComponent(item.path))) != nil else { continue }
			total -= item.size
			if item.path.hasSuffix(".snap") { folders.insert((item.path as NSString).deletingLastPathComponent) }
		}
		for name in folders { removeEmpty(root.appendingPathComponent(name)) }
	}

	/// Removes a folder left without versions, unless one is being saved to it right now.
	private func removeEmpty(_ dir: URL) {
		let pathFile = dir.appendingPathComponent("path")
		guard Self.times(in: dir).isEmpty, let path = try? Data(contentsOf: pathFile) else { return }
		try? FileManager.default.removeItem(at: pathFile)
		if rmdir(dir.path) != 0 { try? path.write(to: pathFile) }
	}
}
