import Foundation

/// One changed file of `git status`. Paths are relative to the repository root.
nonisolated public struct GitChange: Equatable, Sendable {
	public enum Kind: Equatable, Sendable {
		case modified, added, deleted, renamed, untracked, conflicted
	}

	/// How much of the change is in the index, so in the next commit.
	public enum Staging: Equatable, Sendable {
		case none, partial, full
	}

	public let path: String
	/// The earlier path of a renamed or copied file.
	public let original: String?
	public let kind: Kind
	public let staging: Staging
	public let isSubmodule: Bool

	/// A submodule or a nested repository is a folder: it is never thrown away from here.
	public var canDiscard: Bool { kind != .conflicted && !isSubmodule && !path.hasSuffix("/") }
}

nonisolated public struct GitStatus: Equatable, Sendable {
	public var changes: [GitChange] = []
	/// Nil with a detached HEAD.
	public var branch: String?

	public init() {}

	/// Parses `git status --porcelain=v2 --branch -z`.
	public static func parse(_ data: Data) -> GitStatus {
		var status = GitStatus()
		var records = data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }.makeIterator()
		while let record = records.next() {
			if record.hasPrefix("# branch.head ") {
				let name = String(record.dropFirst(14))
				status.branch = name == "(detached)" ? nil : name
				continue
			}
			// The number of space separated fields before the path.
			let fields: Int
			switch record.first {
			case "1": fields = 8
			case "2": fields = 9
			case "u": fields = 10
			case "?": fields = 1
			default: continue
			}
			let parts = record.split(separator: " ", maxSplits: fields, omittingEmptySubsequences: false)
			guard parts.count == fields + 1 else { continue }
			let path = String(parts[fields])
			let original = record.first == "2" ? records.next() : nil
			if record.first == "?" {
				status.changes.append(GitChange(path: path, original: nil, kind: .untracked, staging: .none,
				                                isSubmodule: false))
				continue
			}
			let xy = Array(parts[1])
			guard xy.count == 2 else { continue }
			let kind: GitChange.Kind
			// A copy is a new file; its source is a change of its own.
			let copied = xy.contains("C")
			if record.first == "u" {
				kind = .conflicted
			} else if xy.contains("D") {
				kind = .deleted
			} else if record.first == "2", !copied {
				kind = .renamed
			} else {
				kind = copied || xy.contains("A") ? .added : .modified
			}
			let staging: GitChange.Staging = kind == .conflicted || xy[0] == "." ? .none : xy[1] == "." ? .full : .partial
			status.changes.append(GitChange(path: path, original: copied ? nil : original, kind: kind, staging: staging,
			                                isSubmodule: parts[2].hasPrefix("S")))
		}
		status.changes.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
		return status
	}
}

/// A failed Git command with what Git (or a hook) said.
nonisolated public struct GitFailure: Error, Equatable, Sendable {
	/// Empty when git could not start or ran out of time.
	public let message: String
}

/// The commands of the Git panel. All of them wait for git (call off the main thread) and
/// work in the repository's root.
nonisolated extension GitTool {
	/// The root of the working tree containing `folder`; nil outside a repository.
	public func repositoryRoot(of folder: URL) -> URL? {
		guard let out = try? checked(["rev-parse", "--show-toplevel"], in: folder).get() else { return nil }
		let path = String(decoding: out, as: UTF8.self).trimmingCharacters(in: .newlines)
		return path.isEmpty ? nil : URL(fileURLWithPath: path, isDirectory: true)
	}

	public func status(in root: URL) -> Result<GitStatus, GitFailure> {
		checked(["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all"], in: root).map(GitStatus.parse)
	}

	/// Adds the files as they are on disk (a removed one is removed from the index).
	public func stage(_ paths: [String], in root: URL) -> Result<Data, GitFailure> {
		checked(["--literal-pathspecs", "add", "-A", "--"] + paths, in: root)
	}

	public func unstage(_ changes: [GitChange], in root: URL) -> Result<Data, GitFailure> {
		// Both sides of a rename, or the removal of the earlier file would stay staged.
		let paths = changes.flatMap { [$0.path] + ($0.original.map { [$0] } ?? []) }
		return checked(["--literal-pathspecs", "reset", "-q", "--"] + paths, in: root)
	}

	/// Returns a file to its state at HEAD. What is on disk goes to the Trash first, so
	/// nothing is lost for good.
	public func discard(_ change: GitChange, in root: URL,
	                    trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) })
		-> Result<Void, GitFailure> {
		guard change.canDiscard else { return .failure(GitFailure(message: "")) }
		// Of a rename the earlier path too: a new file may stand there.
		for path in [change.path] + (change.original.map { [$0] } ?? []) {
			let file = root.appendingPathComponent(path)
			// `attributesOfItem` also sees a dangling symbolic link.
			guard (try? FileManager.default.attributesOfItem(atPath: file.path)) != nil else { continue }
			do {
				try trash(file)
			} catch {
				return .failure(GitFailure(message: error.localizedDescription))
			}
		}
		if change.kind == .untracked { return .success(()) }
		if case .failure(let failure) = unstage([change], in: root) { return .failure(failure) }
		// Only files known to HEAD can be checked out; an added or renamed-to one is not.
		let old = change.original ?? change.path
		guard (try? checked(["cat-file", "-e", "HEAD:" + old], in: root).get()) != nil else { return .success(()) }
		return checked(["--literal-pathspecs", "checkout", "-q", "HEAD", "--", old], in: root).map { _ in () }
	}

	/// Commits the index; the project's hooks run, so it may take long.
	public func commit(message: String, amend: Bool, in root: URL,
	                   cancel: CancelToken? = nil) -> Result<Data, GitFailure> {
		checked(["commit", "-q", "-m", message] + (amend ? ["--amend"] : []), in: root, timeout: 600, cancel: cancel)
	}

	public func lastMessage(in root: URL) -> String? {
		guard let out = try? checked(["log", "-1", "--format=%B"], in: root).get() else { return nil }
		return String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
	}

	/// The committed content of a file; nil when HEAD has none.
	public func headContents(path: String, in root: URL) -> Data? {
		try? checked(["cat-file", "blob", "HEAD:" + path], in: root).get()
	}

	private func checked(_ arguments: [String], in directory: URL, timeout: TimeInterval = 30,
	                     cancel: CancelToken? = nil) -> Result<Data, GitFailure> {
		guard let output = run(arguments, in: directory, timeout: timeout, cancel: cancel) else {
			return .failure(GitFailure(message: ""))
		}
		guard output.status == 0 else {
			// Hooks often report on the standard output.
			let text = [output.stderr, output.stdout].map { String(decoding: $0, as: UTF8.self) }
				.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
			return .failure(GitFailure(message: text))
		}
		return .success(output.stdout)
	}
}
