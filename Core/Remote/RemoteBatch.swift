import Foundation

/// What uploading several files of a project at once needs to know before it writes anything.
nonisolated extension RemoteLink {
	public enum Sum: Equatable, Sendable {
		/// As `PosixChecksum.sum` gives it.
		case file(String)
		case missing
		/// Not a file, or one the account cannot read.
		case unreadable
	}

	/// The checksums of files on the server, in the order of `paths`. nil when the server cannot tell.
	public func sums(_ paths: [String]) async -> [Sum]? {
		var sums: [Sum] = []
		for part in Self.parts(paths) {
			guard let output = await run(Self.sumsCommand(part), timeout: 120), output.status == 0,
			      let found = Self.sums(output.stdout, count: part.count) else { return nil }
			sums += found
		}
		return sums
	}

	/// The system of a server limits the length of one argument (128 KB on Linux).
	static func parts(_ paths: [String], limit: Int = 48 << 10) -> [[String]] {
		var parts: [[String]] = [], size = 0
		for path in paths {
			// The command is quoted once more on its way, which makes a quotation mark longer.
			let length = quote(quote(path)).utf8.count + 1
			if parts.isEmpty || size + length > limit {
				parts.append([])
				size = 0
			}
			parts[parts.count - 1].append(path)
			size += length
		}
		return parts
	}

	static func sumsCommand(_ paths: [String]) -> String {
		"""
		for f in \(paths.map(word).joined(separator: " ")); do
		if [ -f "$f" ] && [ -r "$f" ]; then set -- $(cksum < "$f"); echo "$1 $2"
		elif [ -e "$f" ] || [ -L "$f" ]; then echo '?'
		else echo '-'; fi
		done
		"""
	}

	static func sums(_ output: Data, count: Int) -> [Sum]? {
		let lines = String(decoding: output, as: UTF8.self).split(separator: "\n")
		guard lines.count == count else { return nil }
		return lines.map { line in
			line == "-" ? .missing : line.split(separator: " ").count == 2 ? .file(String(line)) : .unreadable
		}
	}
}

nonisolated extension RemoteServer {
	/// The path on the server a local file is mapped to, nil outside the local folder. `root` is the
	/// remote folder as the server resolved it.
	public func remotePath(of file: URL, in project: URL, root: String) -> String? {
		let local = localFolderURL(in: project)
		// Git names files by the resolved path of the repository.
		for folder in [local.path, local.resolvingSymlinksInPath().path] {
			let path = file.standardizedFileURL.path, prefix = folder == "/" ? "/" : folder + "/"
			if path.hasPrefix(prefix) { return (root == "/" ? "" : root) + "/" + path.dropFirst(prefix.count) }
		}
		return nil
	}
}

nonisolated extension GitTool {
	/// A committed version of the file with the checksum `sum`, one of the last `limit` that changed it.
	/// A server that has it has no change of its own.
	public func committedContents(path: String, sum: String, limit: Int = 50, in root: URL) -> Data? {
		guard let size = sum.split(separator: " ").last else { return nil }
		// ":<mode> <mode> <blob before> <blob after> <status>\t<path>"
		let blobs = lines(["--literal-pathspecs", "log", "--raw", "--no-abbrev", "--no-renames", "--format=", "-n", String(limit), "--", path], in: root)
			.flatMap { $0.split(separator: " ").dropFirst(2).prefix(2).map(String.init) }
		var seen = Set<String>()
		let names = blobs.filter { $0.contains { $0 != "0" } && seen.insert($0).inserted }
		guard !names.isEmpty, let sizes = try? checked(["cat-file", "--batch-check=%(objectname) %(objectsize)"], in: root,
		                                               input: Data((names.joined(separator: "\n") + "\n").utf8)).get() else { return nil }
		for line in String(decoding: sizes, as: UTF8.self).split(separator: "\n") {
			let fields = line.split(separator: " ")
			guard fields.count == 2, fields[1] == size,
			      let data = try? checked(["cat-file", "blob", String(fields[0])], in: root).get(), PosixChecksum.sum(data) == sum else { continue }
			return data
		}
		return nil
	}

	/// The files a commit changed against its first parent, also the deleted ones.
	public func changedFiles(in hash: String, root: URL) -> [String]? {
		guard hash.count >= 7, hash.allSatisfy(\.isHexDigit) else { return nil }
		let data = try? checked(["show", "--first-parent", "-m", "--no-renames", "--format=", "--name-only", "-z", hash], in: root).get()
		return data?.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
	}
}
