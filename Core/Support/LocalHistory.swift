import CryptoKit
import Foundation

/// Copies of files taken when they are saved (File › Local History), kept outside projects
/// for `keepDays` days (named versions for good). One folder per file path (SHA-256 of the path, the path itself in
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

	public static let keepDays = 14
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
		if let newest = versions(of: path).first, (try? Data(contentsOf: newest.url)) == data { return }
		let fm = FileManager.default
		let dir = folder(for: path)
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

	/// Versions of `path`, newest first.
	public func versions(of path: String) -> [Version] {
		let dir = folder(for: path)
		let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
		return names.compactMap { name -> Version? in
			guard name.hasSuffix(".snap"), let millis = Int64(name.dropLast(5)) else { return nil }
			let url = dir.appendingPathComponent(name)
			let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
			let label = (try? String(contentsOf: Self.labelURL(url), encoding: .utf8)).flatMap { $0.isEmpty ? nil : $0 }
			return Version(date: Date(timeIntervalSince1970: Double(millis) / 1000), url: url, size: size, label: label)
		}.sorted { $0.date > $1.date }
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
			      path.hasPrefix(prefix), !exists(path), let newest = versions(of: path).first else { continue }
			found.append((path, newest))
		}
		return found.sorted { $0.0 < $1.0 }
	}

	/// Removes versions older than `keepDays` and folders left without versions.
	public func prune(now: Date = Date()) {
		let fm = FileManager.default
		let limit = now.addingTimeInterval(-Double(Self.keepDays) * 86_400)
		for dir in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
			guard let path = try? String(contentsOf: dir.appendingPathComponent("path"), encoding: .utf8) else { continue }
			let all = versions(of: path)
			for version in all where version.date < limit && version.label == nil { try? fm.removeItem(at: version.url) }
			if all.allSatisfy({ $0.date < limit && $0.label == nil }) { try? fm.removeItem(at: dir) }
		}
	}

	/// Megabytes for all versions and changes of several files together, unless settings.json says otherwise.
	public static let defaultLimit = 1024

	/// Removes the oldest versions and changes of several files until the rest takes at most `limit` bytes.
	/// Named versions count, but always stay.
	public func trim(to limit: Int) {
		let fm = FileManager.default, keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
		var total = 0, removable: [(url: URL, date: Date, size: Int)] = []
		guard let all = fm.enumerator(at: root, includingPropertiesForKeys: Array(keys)) else { return }
		for case let url as URL in all {
			guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true, let size = values.fileSize else { continue }
			total += size
			switch url.pathExtension {
			case "snap":
				guard let millis = Int64(url.deletingPathExtension().lastPathComponent), !fm.fileExists(atPath: Self.labelURL(url).path) else { continue }
				removable.append((url, Date(timeIntervalSince1970: Double(millis) / 1000), size))
			case "json": removable.append((url, values.contentModificationDate ?? .distantPast, size))
			default: break
			}
		}
		guard total > limit else { return }
		for item in removable.sorted(by: { $0.date < $1.date }) where total > limit {
			if (try? fm.removeItem(at: item.url)) != nil { total -= item.size }
		}
	}
}
