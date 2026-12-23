import Foundation

nonisolated public enum FileSearchError: Error, Equatable {
	case emptyQuery
	case invalidRegex
}

/// Find in Files: files are read in parallel, `SearchScope` says which, and results are
/// reported per file as soon as a file is done.
nonisolated public enum FileSearcher {
	static let maxFileSize = 20 << 20
	/// How much of a long line is kept around its first match.
	static let maxLineText = 400

	/// Searches `root`. `onFile` is called (serialized, on a background thread) for every file
	/// with matches. Cancelling the task stops the search. `paths` saves reading the folders again.
	public static func search(root: URL, _ options: FileSearchOptions, paths: PathIndex? = nil, onFile: @escaping @Sendable (FileSearchResult) -> Void) async throws -> FileSearchSummary {
		let matcher = try Matcher(options)
		let limit = options.maxMatches > 0 ? options.maxMatches : 20_000
		let skip = Set(options.skip)
		let mask = PathMask(options.mask)
		let folderPrefix = options.folder.isEmpty ? "" : options.folder + "/"
		func wanted(_ rel: String) -> Bool { rel.hasPrefix(folderPrefix) && !skip.contains(rel) && mask.matches(rel) }
		let state = SearchState(limit: limit, emit: onFile)
		let (stream, feed) = AsyncStream.makeStream(of: String.self, bufferingPolicy: .bufferingOldest(512))
		await withTaskGroup(of: Void.self) { group in
			for _ in 0..<max(2, ProcessInfo.processInfo.activeProcessorCount) {
				group.addTask {
					for await rel in stream {
						if Task.isCancelled || state.isFull { continue }
						let left = limit - state.total
						guard let (result, count) = searchFile(root.appendingPathComponent(rel), rel: rel, matcher, limit: left) else { continue }
						state.add(result, count: count)
					}
				}
			}
			group.addTask {
				// The walk blocks on a full buffer, so it runs off the cooperative pool's fast path.
				func send(_ rel: String) -> Bool {
					if state.isFull { return false }
					guard wanted(rel) else { return true }
					while case .dropped = feed.yield(rel) {
						if Task.isCancelled || state.isFull { return false }
						Thread.sleep(forTimeInterval: 0.001)
					}
					return true
				}
				if let only = options.only ?? known(paths, options) {
					for rel in only where !send(rel) { break }
				} else {
					FileWalker.walk(root: root, scope: scope(root, options), visit: send)
				}
				feed.finish()
			}
		}
		var s = FileSearchSummary()
		(s.files, s.matches, s.truncated) = state.snapshot()
		s.cancelled = Task.isCancelled
		return s
	}

	/// The searched files as the index of paths has them, nil when it cannot tell: it is not
	/// read yet, has other choices of folders or is cut off, or the folder asked for is left out of it.
	private static func known(_ paths: PathIndex?, _ options: FileSearchOptions) -> [String]? {
		guard let paths, paths.isReady, paths.count < PathIndex.limit, paths.scope.folders == options.folders,
		      options.folder.isEmpty || !paths.isIgnored(folder: options.folder) else { return nil }
		return paths.trackedFiles().sorted()
	}

	/// A folder asked for by name is searched also when the whole project is searched without it.
	private static func scope(_ root: URL, _ options: FileSearchOptions) -> SearchScope {
		var scope = SearchScope(root: root, folders: options.folders)
		if !options.folder.isEmpty, !scope.reach(of: options.folder, isDirectory: true).isSearched {
			scope.folders.excluded.remove(options.folder)
			scope.folders.included.insert(options.folder)
		}
		return scope
	}

	// MARK: - One file

	/// The matches of one file grouped by line, and their count, nil without matches.
	static func searchFile(_ url: URL, rel: String, _ matcher: Matcher, limit: Int) -> (FileSearchResult, Int)? {
		// Read, not mapped: a file another process truncates meanwhile (checkout, build) would crash the app.
		guard limit > 0, let data = BoundedRead.data(url, limit: maxFileSize) else { return nil }
		return data.withUnsafeBytes { raw -> (FileSearchResult, Int)? in
			let bytes = raw.bindMemory(to: UInt8.self)
			if memchr(bytes.baseAddress, 0, min(bytes.count, 8000)) != nil { return nil } // binary
			let found = matcher.find(in: bytes, data: data, limit: limit)
			guard !found.isEmpty else { return nil }
			return (FileSearchResult(path: rel, lines: group(found, bytes)), found.count)
		}
	}

	private static func group(_ found: [Range<Int>], _ b: UnsafeBufferPointer<UInt8>) -> [FileSearchLine] {
		struct Open { var line: Int, column: Int, text: [UInt8], ranges: [Range<Int>] }
		var out: [Open] = []
		var line = 0, lineStart = 0, scanned = 0
		var lineEnd = -1 // of the current line, found when a match needs it
		func newline(_ from: Int, _ to: Int) -> Int? {
			guard from < to, let base = b.baseAddress, let hit = memchr(base + from, 0x0A, to - from) else { return nil }
			return base.distance(to: UnsafePointer(hit.assumingMemoryBound(to: UInt8.self)))
		}
		for f in found {
			while scanned < f.lowerBound, let i = newline(scanned, f.lowerBound) {
				line += 1
				lineStart = i + 1
				scanned = lineStart
				lineEnd = -1
			}
			scanned = max(scanned, f.lowerBound)
			if lineEnd < 0 { lineEnd = newline(lineStart, b.count) ?? b.count }
			let start = f.lowerBound - lineStart, stop = min(f.upperBound, lineEnd) - lineStart // a match across lines is cut
			if let last = out.indices.last, out[last].line == line {
				let s = start - out[last].column, e = stop - out[last].column
				if s >= 0, e <= out[last].text.count, s <= e { out[last].ranges.append(s..<e) }
				continue
			}
			var text = Array(b[lineStart..<lineEnd])
			var column = 0
			if text.count > maxLineText {
				column = utf8Start(text, max(0, start - maxLineText / 4))
				let cut = utf8Start(text, min(text.count, column + maxLineText))
				text = Array(text[column..<cut])
			}
			while text.last == UInt8(ascii: "\r") { text.removeLast() }
			let s = start - column
			out.append(Open(line: line, column: column, text: text, ranges: [s..<max(s, min(stop - column, text.count))]))
		}
		return out.map { FileSearchLine(line: $0.line, column: $0.column, text: String(decoding: $0.text, as: UTF8.self), ranges: $0.ranges) }
	}

	private static func utf8Start(_ b: [UInt8], _ index: Int) -> Int {
		var i = index
		while i > 0, i < b.count, b[i] & 0xC0 == 0x80 { i -= 1 }
		return i
	}
}

nonisolated private final class SearchState: @unchecked Sendable {
	private let lock = NSLock()
	private let limit: Int
	private let emit: @Sendable (FileSearchResult) -> Void
	private var matches = 0, files = 0

	init(limit: Int, emit: @escaping @Sendable (FileSearchResult) -> Void) {
		self.limit = limit
		self.emit = emit
	}

	var total: Int { lock.withLock { matches } }
	var isFull: Bool { lock.withLock { matches >= limit } }

	func add(_ result: FileSearchResult, count: Int) {
		lock.lock()
		defer { lock.unlock() }
		matches += count
		files += 1
		emit(result)
	}

	func snapshot() -> (Int, Int, Bool) { lock.withLock { (files, matches, matches >= limit) } }
}

/// Literal text (a byte search) or a regular expression (ICU, over the UTF-8 text).
nonisolated struct Matcher: Sendable {
	private let literal: [UInt8]?
	private let regex: NSRegularExpression?
	/// ASCII text in lowercase searched in any case. The bytes tell without the regular expression.
	private let folded: [UInt8]?
	private let wholeWord: Bool

	init(_ o: FileSearchOptions) throws {
		guard !o.query.isEmpty else { throw FileSearchError.emptyQuery }
		wholeWord = o.wholeWord
		folded = !o.regex && !o.caseSensitive && o.query.utf8.allSatisfy { $0 < 0x80 } ? o.query.utf8.map(Self.lower) : nil
		if !o.regex, o.caseSensitive, !o.wholeWord {
			literal = Array(o.query.utf8)
			regex = nil
			return
		}
		literal = nil
		var expr = o.regex ? o.query : NSRegularExpression.escapedPattern(for: o.query)
		if o.wholeWord { expr = "\\b(?:" + expr + ")\\b" }
		var opts: NSRegularExpression.Options = [.anchorsMatchLines]
		if !o.caseSensitive { opts.insert(.caseInsensitive) }
		do { regex = try NSRegularExpression(pattern: expr, options: opts) } catch { throw FileSearchError.invalidRegex }
	}

	private static func lower(_ byte: UInt8) -> UInt8 { byte >= 0x41 && byte <= 0x5A ? byte + 32 : byte }

	/// Letters that match ASCII ones in another case: the Kelvin sign, long s, sharp s and the ligatures.
	private static let unusual: [[UInt8]] = ["\u{212A}", "\u{17F}", "\u{DF}", "\u{1E9E}"].map { Array($0.utf8) } + [[0xEF, 0xAC]]

	private static func hasUnusualCase(_ base: UnsafePointer<UInt8>, _ count: Int) -> Bool {
		unusual.contains { memmem(base, count, $0, $0.count) != nil }
	}

	/// Places of the lowercase ASCII `text` in any case.
	private static func find(_ text: [UInt8], in b: UnsafeBufferPointer<UInt8>, limit: Int) -> [Range<Int>] {
		var out: [Range<Int>] = []
		let n = text.count, first = text[0]
		var at = 0
		while at + n <= b.count {
			if lower(b[at]) == first, (1..<n).allSatisfy({ lower(b[at + $0]) == text[$0] }) {
				out.append(at..<at + n)
				if out.count >= limit { break }
				at += n
			} else {
				at += 1
			}
		}
		return out
	}

	/// Byte ranges of the matches (at most `limit`). Empty matches are not results.
	func find(in b: UnsafeBufferPointer<UInt8>, data: Data, limit: Int) -> [Range<Int>] {
		var out: [Range<Int>] = []
		if let literal, let base = b.baseAddress {
			let n = literal.count
			var at = 0
			while out.count < limit, at + n <= b.count,
			      let p = memmem(base + at, b.count - at, literal, n) {
				let i = base.distance(to: p.assumingMemoryBound(to: UInt8.self))
				out.append(i..<i + n)
				at = i + n
			}
			return out
		}
		if let folded, let base = b.baseAddress, !Self.hasUnusualCase(base, b.count) {
			let found = Self.find(folded, in: b, limit: wholeWord ? 1 : limit)
			if found.isEmpty { return out }
			if !wholeWord { return String(validatingUTF8Data: data) == nil ? out : found }
		}
		guard let regex, let text = String(validatingUTF8Data: data) else { return out } // invalid UTF-8: not text
		let ns = text as NSString
		let ascii = ns.length == b.count
		// Progress reports come without a match. A pattern that backtracks for minutes can be cancelled in them.
		regex.enumerateMatches(in: text, options: .reportProgress, range: NSRange(location: 0, length: ns.length)) { m, _, stop in
			guard let r = m?.range else {
				if Task.isCancelled { stop.pointee = true }
				return
			}
			guard r.length > 0 else { return }
			if ascii {
				out.append(r.location..<r.location + r.length)
			} else {
				let lo = text.utf16.index(text.utf16.startIndex, offsetBy: r.location), hi = text.utf16.index(lo, offsetBy: r.length)
				out.append(text.utf8.distance(from: text.utf8.startIndex, to: lo)..<text.utf8.distance(from: text.utf8.startIndex, to: hi))
			}
			if out.count >= limit { stop.pointee = true }
		}
		return out
	}
}

nonisolated private extension String {
	/// nil unless the data is valid UTF-8.
	init?(validatingUTF8Data data: Data) {
		guard let s = String(data: data, encoding: .utf8) else { return nil }
		self = s
	}
}
