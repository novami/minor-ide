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

	/// Which lines of a region are in the next commit: committed ones it removes and ones from the
	/// disk it adds, by their numbers in the two versions.
	public struct Lines: Equatable, Sendable {
		public var removed: Set<Int> = []
		public var added: Set<Int> = []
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
		return Self.joined(lines)
	}

	private enum Piece {
		case same(Int), old(Int), new(Int)
	}

	/// A region as its unchanged, removed and added lines. Of lines that replace others the first new
	/// one follows the first old one and so on, so a replaced line stays in its place when it goes into
	/// the commit alone.
	private func pieces(_ region: Region) -> [Piece] {
		var pieces: [Piece] = []
		var old: [Int] = [], new: [Int] = []
		func flush() {
			for index in 0..<max(old.count, new.count) {
				if index < old.count { pieces.append(.old(old[index])) }
				if index < new.count { pieces.append(.new(new[index])) }
			}
			(old, new) = ([], [])
		}
		for run in LineDiff.diff(Self.keys(Array(base[region.base])), Self.keys(Array(working[region.working]))) {
			switch run.kind {
			case .equal:
				flush()
				pieces += run.old.map { .same(region.base.lowerBound + $0) }
			case .delete: old += run.old.map { region.base.lowerBound + $0 }
			case .insert: new += run.new.map { region.working.lowerBound + $0 }
			}
		}
		flush()
		return pieces
	}

	/// All lines of a region that can be chosen.
	public func changedLines(_ region: Region) -> Lines {
		pieces(region).reduce(into: Lines()) { lines, piece in
			switch piece {
			case .same: break
			case .old(let line): lines.removed.insert(line)
			case .new(let line): lines.added.insert(line)
			}
		}
	}

	/// The lines of a region that are in the next commit. nil when the index has a line from neither
	/// version (it was edited after it went there), then only the whole region can be chosen.
	/// `known` is the last choice made: with repeated lines several choices give the same text.
	public func chosenLines(_ region: Region, known: Lines? = nil) -> Lines? {
		if let known, joined(region, known) == Self.joined(Array(index[region.index])) { return known }
		switch region.state {
		case .none: return Lines()
		case .full: return changedLines(region)
		case .partial: break
		}
		let pieces = pieces(region)
		// The last line may lack its line break only because it is the last one.
		func text(_ line: Data) -> Data { Data(line.prefix { $0 != 0x0A && $0 != 0x0D }) }
		let staged = index[region.index].map(text)
		let lines = pieces.map { piece in
			switch piece {
			case .same(let line), .old(let line): text(base[line])
			case .new(let line): text(working[line])
			}
		}
		let width = staged.count + 1
		guard (pieces.count + 1) * width <= 16 << 20 else { return nil }
		func isOptional(_ piece: Piece) -> Bool { if case .same = piece { false } else { true } }
		// fits[i * width + j]: the pieces from i on can give the staged lines from j on.
		var fits = [Bool](repeating: false, count: (pieces.count + 1) * width)
		fits[pieces.count * width + staged.count] = true
		for i in pieces.indices.reversed() {
			for j in 0..<width {
				fits[i * width + j] = isOptional(pieces[i]) && fits[(i + 1) * width + j]
					|| j < staged.count && fits[(i + 1) * width + j + 1] && lines[i] == staged[j]
			}
		}
		guard fits[0] else { return nil }
		var chosen = Lines(), j = 0
		for i in pieces.indices {
			let taken = j < staged.count && fits[(i + 1) * width + j + 1] && lines[i] == staged[j]
			if taken { j += 1 }
			switch pieces[i] {
			case .same: break
			case .old(let line): if !taken { chosen.removed.insert(line) }
			case .new(let line): if taken { chosen.added.insert(line) }
			}
		}
		return chosen
	}

	/// The index with only the `chosen` lines of `region`.
	public func choosing(_ chosen: Lines, in region: Region) -> Data {
		Self.joined(Array(index[..<region.index.lowerBound]) + [joined(region, chosen)] + index[region.index.upperBound...])
	}

	private func joined(_ region: Region, _ chosen: Lines) -> Data {
		Self.joined(pieces(region).compactMap { piece in
			switch piece {
			case .same(let line): base[line]
			case .old(let line): chosen.removed.contains(line) ? nil : base[line]
			case .new(let line): chosen.added.contains(line) ? working[line] : nil
			}
		})
	}

	/// A last line without a line break gets one when another line follows it now.
	private static func joined(_ lines: [Data]) -> Data {
		lines.reduce(into: Data()) { data, line in
			if let last = data.last, last != 0x0A, !line.isEmpty { data.append(0x0A) }
			data.append(line)
		}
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
		return put(stage.toggled(region), of: change, stage, in: root)
	}

	/// Makes `lines` the only ones of a region that are in the index, as `toggle` does with all of them.
	public func choose(_ lines: PartialStage.Lines, of region: PartialStage.Region, of change: GitChange, in root: URL) -> Result<Data, GitFailure> {
		guard let stage = partialStage(of: change, in: root), stage.regions.contains(region) else { return .success(Data()) }
		return put(stage.choosing(lines, in: region), of: change, stage, in: root)
	}

	/// Makes `data` the content of the file in the index.
	private func put(_ data: Data, of change: GitChange, _ stage: PartialStage, in root: URL) -> Result<Data, GitFailure> {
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
