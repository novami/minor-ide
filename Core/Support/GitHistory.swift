import Foundation

nonisolated public struct GitCommit: Equatable, Sendable {
	public let hash: String
	public let author: String
	public let date: Date
	public let subject: String

	public var shortHash: String { String(hash.prefix(8)) }
}

/// A line of a file with the commit that last changed it. `hash` is all zeros for a line
/// that is not committed yet.
nonisolated public struct GitBlameLine: Equatable, Sendable {
	public let hash: String
	public let author: String
	public let date: Date
	public let summary: String
	public let text: String

	public var isCommitted: Bool { hash.contains { $0 != "0" } }
	public var shortHash: String { String(hash.prefix(8)) }
}

/// The history of a repository or a file and who changed which line.
nonisolated extension GitTool {
	/// The newest commits first, of the whole repository or of one file (followed across renames).
	public func log(path: String? = nil, limit: Int = 300, in root: URL) -> Result<[GitCommit], GitFailure> {
		let target = path.map { ["--follow", "--", $0] } ?? []
		return checked(["--literal-pathspecs", "log", "-z", "-n", String(limit), "--format=%H%x1f%an%x1f%at%x1f%s"] + target,
		               in: root).map(Self.parseLog)
	}

	static func parseLog(_ data: Data) -> [GitCommit] {
		String(decoding: data, as: UTF8.self).split(separator: "\0").compactMap { record in
			let fields = record.split(separator: "\u{1f}", maxSplits: 3, omittingEmptySubsequences: false)
			guard fields.count == 4, let time = TimeInterval(fields[2]) else { return nil }
			return GitCommit(hash: String(fields[0]), author: String(fields[1]),
			                 date: Date(timeIntervalSince1970: time), subject: String(fields[3]))
		}
	}

	/// The message and changes of a commit, of one file of it when `path` is given. Programs
	/// configured in the repository do not run, and a huge change is cut short.
	public func show(_ hash: String, path: String? = nil, in root: URL) -> Result<String, GitFailure> {
		guard hash.count >= 7, hash.allSatisfy(\.isHexDigit) else { return .failure(GitFailure(message: "")) }
		let target = path.map { ["--", $0] } ?? []
		return checked(["--literal-pathspecs", "show", "--no-color", "--no-ext-diff", "--no-textconv", "--patch", "--stat",
		                "--format=%an <%ae>%n%aD%n%n%B", hash] + target, in: root).map {
			String(decoding: $0.prefix(2 << 20), as: UTF8.self)
		}
	}

	/// The lines of a file as on disk, each with the commit that last changed it.
	public func blame(path: String, in root: URL) -> Result<[GitBlameLine], GitFailure> {
		checked(["--literal-pathspecs", "blame", "--porcelain", "--", path], in: root, timeout: 60).map(Self.parseBlame)
	}

	static func parseBlame(_ data: Data) -> [GitBlameLine] {
		struct Info { var author = "", summary = "", time: TimeInterval = 0 }
		var infos: [String: Info] = [:]
		var lines: [GitBlameLine] = []
		var hash = ""
		for line in String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false) {
			if line.hasPrefix("\t") {
				let info = infos[hash] ?? Info()
				lines.append(GitBlameLine(hash: hash, author: info.author, date: Date(timeIntervalSince1970: info.time),
				                          summary: info.summary, text: String(line.dropFirst())))
			} else if let first = line.split(separator: " ").first, first.count == 40, first.allSatisfy(\.isHexDigit) {
				hash = String(first)
			} else if line.hasPrefix("author ") {
				infos[hash, default: Info()].author = String(line.dropFirst(7))
			} else if line.hasPrefix("author-time "), let time = TimeInterval(line.dropFirst(12)) {
				infos[hash, default: Info()].time = time
			} else if line.hasPrefix("summary ") {
				infos[hash, default: Info()].summary = String(line.dropFirst(8))
			}
		}
		return lines
	}
}
