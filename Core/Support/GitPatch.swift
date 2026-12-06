import Foundation

/// The hunks of one file's `git diff`, to stage or unstage one at a time.
nonisolated public struct GitHunks: Equatable, Sendable {
	public struct Hunk: Equatable, Sendable {
		/// The `@@ -1,3 +1,4 @@` line.
		public let header: String
		/// The lines after it, each with its line break.
		public let body: [Data]
	}

	/// The lines before the first hunk (`diff --git`, `index`, `---`, `+++`).
	public let preamble: Data
	public let hunks: [Hunk]

	/// Binary files, mode changes and empty diffs have no hunks.
	public static func parse(_ diff: Data) -> GitHunks {
		var preamble = Data()
		var hunks: [Hunk] = []
		var header: String?
		var body: [Data] = []
		func close() {
			if let header { hunks.append(Hunk(header: header, body: body)) }
			body = []
		}
		var start = diff.startIndex
		while start < diff.endIndex {
			let end = diff[start...].firstIndex(of: 0x0A).map { diff.index(after: $0) } ?? diff.endIndex
			let line = Data(diff[start..<end])
			start = end
			if line.starts(with: Data("@@ ".utf8)) {
				close()
				header = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .newlines)
			} else if header == nil {
				preamble.append(line)
			} else {
				body.append(line)
			}
		}
		close()
		return GitHunks(preamble: preamble, hunks: hunks)
	}

	/// A patch holding only this hunk, for `git apply`.
	public func patch(_ hunk: Hunk) -> Data {
		var data = preamble
		data.append(Data((hunk.header + "\n").utf8))
		hunk.body.forEach { data.append($0) }
		return data
	}
}

nonisolated extension GitTool {
	/// The hunks of the working tree against the index, or of the index against HEAD.
	public func hunks(of path: String, staged: Bool, in root: URL) -> Result<GitHunks, GitFailure> {
		let arguments = ["--literal-pathspecs", "diff", "--no-color", "--no-ext-diff", "--no-renames", "--submodule=short"]
		return checked(arguments + (staged ? ["--cached"] : []) + ["--", path], in: root).map(GitHunks.parse)
	}

	/// Puts one hunk into the index, or takes it out of it.
	public func apply(_ hunk: GitHunks.Hunk, of hunks: GitHunks, staged: Bool, in root: URL) -> Result<Data, GitFailure> {
		checked(["apply", "--cached", "--recount", "--whitespace=nowarn"] + (staged ? ["--reverse"] : []) + ["-"],
		        in: root, input: hunks.patch(hunk))
	}
}
