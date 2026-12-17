import Foundation

/// A file as committed, as it is in the index and as it is on disk, cut into the places where
/// they differ, so each place can go into the next commit on its own.
nonisolated public struct PartialStage: Equatable, Sendable {
	public struct Region: Equatable, Sendable {
		public enum State: Equatable, Sendable { case none, partial, full }
		/// Line ranges in the three versions.
		public let base: Range<Int>
		public let index: Range<Int>
		public let working: Range<Int>
		public let state: State
	}

	/// Lines with their line breaks.
	public let base: [Data]
	public let index: [Data]
	public let working: [Data]
	public let regions: [Region]

	public init(base: Data, index: Data, working: Data) {
		self.base = Self.lines(base)
		self.index = Self.lines(index)
		self.working = Self.lines(working)
		let keys = (base: Self.keys(self.base), index: Self.keys(self.index), working: Self.keys(self.working))
		let staged = Self.hunks(keys.base, keys.index), open = Self.hunks(keys.base, keys.working)
		// Changes of either side that overlap or touch belong to one region.
		var spans: [Range<Int>] = []
		for hunk in (staged + open).sorted(by: { $0.old.lowerBound < $1.old.lowerBound }) {
			if let last = spans.last, hunk.old.lowerBound <= last.upperBound {
				spans[spans.count - 1] = last.lowerBound..<max(last.upperBound, hunk.old.upperBound)
			} else {
				spans.append(hunk.old)
			}
		}
		func range(of span: Range<Int>, _ hunks: [Hunk]) -> Range<Int> {
			var start = span.lowerBound, end = span.upperBound
			for hunk in hunks {
				let delta = hunk.new.count - hunk.old.count
				if hunk.old.upperBound < span.lowerBound {
					start += delta
					end += delta
				} else if hunk.old.lowerBound <= span.upperBound {
					end += delta
				}
			}
			return start..<end
		}
		regions = spans.map { span in
			let index = range(of: span, staged), working = range(of: span, open)
			let state: Region.State = keys.index[index] == keys.working[working] ? .full
				: keys.index[index] == keys.base[span] ? .none : .partial
			return Region(base: span, index: index, working: working, state: state)
		}
	}

	/// The index with `region` as on disk, or as committed when it already is as on disk.
	public func toggled(_ region: Region) -> Data {
		var lines = index
		lines.replaceSubrange(region.index, with: region.state == .full ? base[region.base] : working[region.working])
		return lines.reduce(into: Data()) { $0.append($1) }
	}

	/// True when `data` has the lines of `version`, line endings aside.
	public static func same(_ data: Data, _ version: [Data]) -> Bool { keys(lines(data)) == keys(version) }

	private typealias Hunk = (old: Range<Int>, new: Range<Int>)

	private static func hunks(_ a: [Data], _ b: [Data]) -> [Hunk] {
		var hunks: [Hunk] = []
		var open = false
		for run in LineDiff.diff(a, b) {
			guard run.kind != .equal else {
				open = false
				continue
			}
			if open {
				let last = hunks[hunks.count - 1]
				hunks[hunks.count - 1] = (last.old.lowerBound..<run.old.upperBound, last.new.lowerBound..<run.new.upperBound)
			} else {
				hunks.append((run.old, run.new))
				open = true
			}
		}
		return hunks
	}

	private static func lines(_ data: Data) -> [Data] {
		var lines: [Data] = []
		var start = data.startIndex
		while start < data.endIndex {
			let end = data[start...].firstIndex(of: 0x0A).map { data.index(after: $0) } ?? data.endIndex
			lines.append(Data(data[start..<end]))
			start = end
		}
		return lines
	}

	/// Git may convert CRLF on the way into the index, so it does not count as a change.
	private static func keys(_ lines: [Data]) -> [Data] {
		lines.map { line in
			guard line.count > 1, line.suffix(2).elementsEqual([0x0D, 0x0A]) else { return line }
			return Data(line.dropLast(2)) + Data([0x0A])
		}
	}
}

nonisolated extension GitTool {
	/// Nil for what has no lines to choose from: binary, huge, a link, an LFS pointer.
	public func partialStage(of change: GitChange, in root: URL) -> PartialStage? {
		guard !change.isSubmodule, !change.path.hasSuffix("/") else { return nil }
		let file = root.appendingPathComponent(change.path)
		let limit = 8 << 20
		var working = Data()
		if let attributes = try? FileManager.default.attributesOfItem(atPath: file.path) {
			guard attributes[.type] as? FileAttributeType == .typeRegular,
			      (attributes[.size] as? Int ?? .max) <= limit, let data = try? Data(contentsOf: file) else { return nil }
			working = data
		}
		let base = headContents(path: change.original ?? change.path, in: root) ?? Data()
		let index = contents(path: change.path, at: "", in: root) ?? Data()
		for data in [base, index, working] {
			guard data.count <= limit, !data.prefix(8000).contains(0),
			      !data.starts(with: Data("version https://git-lfs".utf8)) else { return nil }
		}
		return PartialStage(base: base, index: index, working: working)
	}

	/// Puts one region of a file into the index, or takes it out of it. Does nothing when the
	/// file is no longer as `region` describes it.
	public func toggle(_ region: PartialStage.Region, of change: GitChange, in root: URL) -> Result<Data, GitFailure> {
		guard let stage = partialStage(of: change, in: root), stage.regions.contains(region) else { return .success(Data()) }
		let data = stage.toggled(region)
		if PartialStage.same(data, stage.working) { return self.stage([change.path], in: root) }
		if PartialStage.same(data, stage.base) { return unstage([change], in: root) }
		let path = change.path
		return checked(["hash-object", "-w", "--stdin", "--path=" + path], in: root, input: data).flatMap { out in
			let object = String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
			return checked(["update-index", "--add", "--cacheinfo", "\(mode(of: path, in: root)),\(object),\(path)"], in: root)
		}
	}

	/// The file mode in the index or at HEAD, else by the file on disk.
	private func mode(of path: String, in root: URL) -> String {
		for arguments in [["ls-files", "-s"], ["ls-tree", "HEAD"]] {
			let out = try? checked(["--literal-pathspecs"] + arguments + ["--", path], in: root).get()
			if let out, out.count > 6 { return String(decoding: out.prefix(6), as: UTF8.self) }
		}
		return FileManager.default.isExecutableFile(atPath: root.appendingPathComponent(path).path) ? "100755" : "100644"
	}
}
