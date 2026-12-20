import Foundation

/// A folder of this Mac and where the program that Xdebug runs in sees it (a container mount, a remote copy).
nonisolated public struct PathMapping: Equatable, Sendable {
	public let local: String
	public let remote: String

	public init(local: String, remote: String) {
		self.local = Self.trimmed(local)
		self.remote = Self.trimmed(remote)
	}

	private static func trimmed(_ path: String) -> String {
		path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
	}

	private static func replace(_ path: String, _ from: String, _ to: String) -> String? {
		if path == from { return to }
		let prefix = from == "/" ? "/" : from + "/"
		guard path.hasPrefix(prefix) else { return nil }
		return (to == "/" ? "" : to) + "/" + path.dropFirst(prefix.count)
	}

	/// The path a program sees for a file of this Mac. The longest folder that holds it wins.
	public static func remote(_ path: String, _ mappings: [PathMapping]) -> String {
		for mapping in mappings.sorted(by: { $0.local.count > $1.local.count }) {
			if let found = replace(path, mapping.local, mapping.remote) { return found }
		}
		return path
	}

	/// The path on this Mac of a file the program names.
	public static func local(_ path: String, _ mappings: [PathMapping]) -> String {
		for mapping in mappings.sorted(by: { $0.remote.count > $1.remote.count }) {
			if let found = replace(path, mapping.remote, mapping.local) { return found }
		}
		return path
	}
}
