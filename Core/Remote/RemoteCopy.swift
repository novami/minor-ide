import CryptoKit
import Foundation

/// A file of a server edited here: a local copy in the application's own folder with what the
/// server had when it was read. It outlives a quit, so changes not uploaded yet are not lost.
nonisolated public struct RemoteCopy: Codable, Equatable, Sendable {
	public let server: UUID
	/// The absolute path on the server.
	public let path: String
	/// The project it was opened in.
	public let project: String

	public init(server: UUID, path: String, project: String) {
		self.server = server
		self.path = path
		self.project = project
	}

	static let root = AppData.folder.appendingPathComponent("Remote")

	private var folder: URL {
		let key = [server.uuidString, path, project].joined(separator: "\0")
		return Self.root.appendingPathComponent(SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined())
	}

	private var baseURL: URL { folder.appendingPathComponent("base") }
	private var descriptionURL: URL { folder.appendingPathComponent("copy.json") }
	/// The name comes from the server, it has to stay a name.
	public var name: String? {
		let name = (path as NSString).lastPathComponent
		return name.isEmpty || name == "." || name == ".." || name.contains("/") || name.contains("\0") ? nil : name
	}

	/// The file to edit, in a folder of its own so that any name is free there.
	public var file: URL { folder.appendingPathComponent("file").appendingPathComponent(name ?? "file") }

	/// The copy whose file `url` is, nil for any other file.
	public init?(at url: URL) {
		let path = url.standardizedFileURL.path
		guard path.hasPrefix(Self.root.standardizedFileURL.path + "/") else { return nil }
		let description = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("copy.json")
		guard let data = BoundedRead.data(description, limit: 1 << 16), let copy = try? JSONDecoder().decode(Self.self, from: data),
		      copy.file.standardizedFileURL.path == path else { return nil }
		self = copy
	}

	/// What the server had when the file was read or uploaded last.
	public var base: Data? { try? Data(contentsOf: baseURL) }

	/// The saved file differs from what the server had.
	public var hasChanges: Bool {
		guard let content = try? Data(contentsOf: file) else { return false }
		return content != base
	}

	/// Remembers what the server has now.
	public func setBase(_ data: Data) throws { try data.write(to: baseURL, options: .atomic) }

	/// Puts the content read from the server into the file.
	public func store(_ data: Data) throws {
		guard name != nil else { throw CocoaError(.fileWriteInvalidFileName) }
		let fm = FileManager.default
		// Only this user may read what came from the server.
		try fm.createDirectory(at: Self.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
		try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
		try JSONEncoder().encode(self).write(to: descriptionURL, options: .atomic)
		try setBase(data)
		try data.write(to: file, options: .atomic)
	}

	public func remove() { try? FileManager.default.removeItem(at: folder) }
}
