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

	/// The hunk cut at the unchanged lines between its groups of changes, as `git add -p` does with
	/// `s`: each part keeps the context around its changes, so neighbouring parts share the lines
	/// between them. A hunk with one group of changes comes back as it is.
	public static func split(_ hunk: Hunk) -> [Hunk] {
		// Lines with the "\ No newline" marker that follows them.
		var lines: [(kind: UInt8, data: [Data])] = []
		for data in hunk.body {
			let kind = data.first ?? 0x20
			if kind == 0x5C, !lines.isEmpty {
				lines[lines.count - 1].data.append(data)
			} else {
				lines.append((kind, [data]))
			}
		}
		func isChange(_ index: Int) -> Bool { lines[index].kind == 0x2B || lines[index].kind == 0x2D }
		var groups: [Range<Int>] = []
		var i = 0
		while i < lines.count {
			guard isChange(i) else {
				i += 1
				continue
			}
			let start = i
			while i < lines.count, isChange(i) { i += 1 }
			groups.append(start..<i)
		}
		guard groups.count > 1, let numbers = Self.numbers(of: hunk.header) else { return [hunk] }
		var before: [(old: Int, new: Int)] = [(0, 0)]
		for line in lines {
			let last = before[before.count - 1]
			before.append((last.old + (line.kind == 0x2B ? 0 : 1), last.new + (line.kind == 0x2D ? 0 : 1)))
		}
		return groups.indices.map { n in
			let start = n == 0 ? 0 : groups[n - 1].upperBound
			let end = n == groups.count - 1 ? lines.count : groups[n + 1].lowerBound
			let old = before[end].old - before[start].old
			let new = before[end].new - before[start].new
			let header = "@@ -\(numbers.old + before[start].old),\(old) +\(numbers.new + before[start].new),\(new) @@" + numbers.rest
			return Hunk(header: header, body: lines[start..<end].flatMap(\.data))
		}
	}

	/// The starts of `@@ -1,3 +4,5 @@ rest` and what follows the closing `@@`.
	private static func numbers(of header: String) -> (old: Int, new: Int, rest: String)? {
		let parts = header.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: false)
		guard parts.count >= 4, parts[0] == "@@", parts[1].hasPrefix("-"), parts[2].hasPrefix("+"), parts[3] == "@@",
		      let old = Int(parts[1].dropFirst().prefix { $0 != "," }),
		      let new = Int(parts[2].dropFirst().prefix { $0 != "," }) else { return nil }
		return (old, new, parts.count > 4 ? " " + parts[4] : "")
	}

	/// The hunks with the one at `index` cut into parts.
	public func splitting(at index: Int) -> GitHunks {
		guard hunks.indices.contains(index) else { return self }
		var all = hunks
		all.replaceSubrange(index...index, with: Self.split(hunks[index]))
		return GitHunks(preamble: preamble, hunks: all)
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
