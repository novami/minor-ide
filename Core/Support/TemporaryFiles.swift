import Foundation

/// Temporary files and folders of the application. Their names carry the process that made
/// them, so that what a crash or a quit in the middle of work left behind can be removed later
/// without touching the files of a running instance.
nonisolated public enum TemporaryFiles {
	private static let prefix = "mi-"

	private static var own: String { prefix + String(ProcessInfo.processInfo.processIdentifier) + "-" }

	/// A new path in `base`; nothing is created.
	public static func url(in base: URL = FileManager.default.temporaryDirectory) -> URL {
		base.appendingPathComponent(own + String(UUID().uuidString.prefix(8)))
	}

	/// A new folder in the temporary directory only this user can enter, its path short enough
	/// for a socket; nil with `errno` set when it cannot be made.
	public static func makeFolder() -> String? {
		var template = Array((NSTemporaryDirectory() as NSString).appendingPathComponent(own + "XXXXXX").utf8CString)
		return template.withUnsafeMutableBufferPointer { buffer in
			buffer.baseAddress.flatMap { mkdtemp($0) }.map { String(cString: $0) }
		}
	}

	/// Removes from `base` what processes that no longer run left there.
	public static func sweep(_ base: URL = FileManager.default.temporaryDirectory) {
		let fm = FileManager.default
		for name in (try? fm.contentsOfDirectory(atPath: base.path)) ?? [] {
			guard name.hasPrefix(prefix), let pid = pid_t(name.dropFirst(prefix.count).prefix { $0 != "-" }),
			      pid > 0, kill(pid, 0) != 0, errno == ESRCH else { continue }
			try? fm.removeItem(at: base.appendingPathComponent(name))
		}
	}
}
