import Foundation

/// Which lines of a file the tests ran.
nonisolated public struct FileCoverage: Equatable, Sendable {
	/// By 1-based line, false for one no test ran. Lines without code are missing.
	public var lines: [Int: Bool] = [:]
	/// Statements, as the tools count them.
	public var covered = 0
	public var total = 0

	public init() {}

	/// Rounded down, so that 100 means everything.
	public var percent: Int { Self.percent(covered, of: total) }

	public static func percent(_ covered: Int, of total: Int) -> Int { total == 0 ? 0 : covered * 100 / total }
}

/// Reads what `ProjectRun.Command.measuring(to:)` had written: a Clover report (PHPUnit, Nette Tester, Vitest)
/// or a profile of `go test`. It comes from code of the project: only files inside it are kept.
nonisolated public enum TestCoverage {
	private static let maxSize = 64 << 20, maxLine = 10_000_000

	/// By path in the project as the project names it. Nil when nothing was measured.
	public static func files(of command: ProjectRun.Command, report: URL, root: URL) -> [String: FileCoverage]? {
		guard let suite = command.suite, var data = BoundedRead.data(URL(fileURLWithPath: command.coverageFile(in: report.path)), limit: maxSize), !data.isEmpty else { return nil }
		// A report written in a container names the files as they are there.
		if let container = command.container { data = Data(container.hostText(String(decoding: data, as: UTF8.self)).utf8) }
		let found = switch suite {
		case .go: go(String(decoding: data, as: UTF8.self), module: GoModules.base(of: command.directory, root: root), root: root)
		case .phpunit, .tester, .vitest: clover(data, root: root)
		}
		return found.isEmpty ? nil : found
	}

	/// Results of several kinds of tests. A line one of them ran is covered.
	public static func merge(_ one: [String: FileCoverage], _ other: [String: FileCoverage]) -> [String: FileCoverage] {
		one.merging(other) { a, b in
			var result = a
			result.lines.merge(b.lines) { $0 || $1 }
			// Two tools on one file: what they count may differ, so its lines are counted.
			result.total = result.lines.count
			result.covered = result.lines.values.count { $0 }
			return result
		}
	}

	private static func path(_ name: String, in folder: URL, root: URL) -> String? {
		TestReport.projectFile(name, in: folder, root: root)?.standardizedFileURL.path
	}

	// MARK: Clover

	static func clover(_ data: Data, root: URL) -> [String: FileCoverage] {
		let reader = CloverReader()
		let parser = XMLParser(data: data)
		parser.delegate = reader
		guard parser.parse() else { return [:] }
		var result: [String: FileCoverage] = [:]
		for (name, lines) in reader.files where !lines.isEmpty {
			guard let path = path(name, in: root, root: root) else { continue }
			var file = FileCoverage()
			file.lines = lines
			file.total = lines.count
			file.covered = lines.values.count { $0 }
			result[path] = file
		}
		return result
	}

	private final class CloverReader: NSObject, XMLParserDelegate {
		var files: [String: [Int: Bool]] = [:]
		private var current: String?

		func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
		            qualifiedName: String?, attributes: [String: String]) {
			if element == "file" {
				// Vitest names a file by its last part only.
				current = attributes["path"] ?? attributes["name"]
			} else if element == "line", ["stmt", "cond"].contains(attributes["type"]), let current,
			          let line = attributes["num"].flatMap({ Int($0) }), (1...TestCoverage.maxLine).contains(line) {
				let ran = (attributes["count"].flatMap { Int($0) } ?? 0) > 0
				files[current, default: [:]][line] = files[current]?[line] == true || ran
			}
		}

		func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
			if element == "file" { current = nil }
		}
	}

	// MARK: go test

	/// Lines like `example.com/m/pkg/a.go:3.14,5.2 2 1`: a block from line 3 to 5 with two statements
	/// that ran.
	static func go(_ profile: String, module base: URL, root: URL) -> [String: FileCoverage] {
		guard let module = GoModules.name(base) else { return [:] }
		struct Block: Hashable { let first, last: Int, place: Substring }
		// A package tested from several others has each block several times.
		var files: [Substring: [Block: (statements: Int, ran: Bool)]] = [:]
		for line in profile.split(whereSeparator: \.isNewline) {
			guard let colon = line.lastIndex(of: ":"), !line.hasPrefix("mode:") else { continue }
			let words = line[line.index(after: colon)...].split(separator: " ")
			guard words.count == 3, let statements = Int(words[1]), (0...maxLine).contains(statements), let count = Int(words[2]) else { continue }
			let ends = words[0].split(separator: ",").compactMap { $0.split(separator: ".").first.flatMap { Int($0) } }
			guard ends.count == 2, ends[0] >= 1, ends[0] <= ends[1], ends[1] <= maxLine, ends[1] - ends[0] < 100_000 else { continue }
			let block = Block(first: ends[0], last: ends[1], place: words[0])
			let ran = files[line[..<colon]]?[block]?.ran == true || count > 0
			files[line[..<colon], default: [:]][block] = (statements, ran)
		}
		var result: [String: FileCoverage] = [:]
		for (name, blocks) in files {
			guard name.hasPrefix(module + "/"), let path = path(String(name.dropFirst(module.count + 1)), in: base, root: root) else { continue }
			var file = FileCoverage()
			for (block, value) in blocks where value.statements > 0 {
				file.total += value.statements
				if value.ran { file.covered += value.statements }
				// Blocks share the lines of their braces, such a line counts as run when one of them ran.
				for line in block.first...block.last { file.lines[line] = file.lines[line] == true || value.ran }
			}
			if file.total > 0 { result[path] = file }
		}
		return result
	}
}
