import Foundation

/// Reads a file of a project that may be hostile: only a regular file, never more than `limit`
/// bytes. A link to `/dev/zero`, a FIFO or a socket would otherwise fill the memory or block the
/// reader for good (`Data(contentsOf:)` reads to the end).
nonisolated public enum BoundedRead {
	/// Enough for any configuration file a project has.
	public static let configurationLimit = 1 << 20

	/// nil when the file is not a regular file, is larger than `limit` or cannot be read.
	public static func data(_ url: URL, limit: Int = configurationLimit) -> Data? {
		// A FIFO opens without waiting for a writer.
		let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
		guard fd >= 0 else { return nil }
		defer { close(fd) }
		var info = stat()
		guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit else { return nil }
		var data = Data(count: Int(info.st_size))
		var done = 0
		while done < data.count {
			let count = data.withUnsafeMutableBytes { buffer in
				buffer.baseAddress.map { read(fd, $0 + done, buffer.count - done) } ?? -1
			}
			if count <= 0 { break }
			done += count
		}
		data.removeSubrange(done...)
		return data
	}

	public static func text(_ url: URL, limit: Int = configurationLimit) -> String? {
		data(url, limit: limit).flatMap { String(data: $0, encoding: .utf8) }
	}

	/// Only the type check: for a file opened by the user, which may be large.
	public static func isRegularFile(_ url: URL) -> Bool {
		var info = stat()
		return stat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
	}
}
