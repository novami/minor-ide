import Foundation

/// A failed test of a run, read from the report of `ProjectRun.Command.reporting(to:)`.
nonisolated public struct TestFailure: Equatable, Sendable {
	public let name: String
	/// All that was said about it. May have several lines.
	public let message: String
	/// A file of the project and its 1-based line, when the report names one.
	public let file: URL?
	public let line: Int?
}

/// Reads the failed tests from a JUnit report (PHPUnit, Nette Tester) or from the output of
/// `go test`. The reports come from code of the project: only files inside it are linked.
nonisolated public enum TestReport {
	private static let maxFailures = 500, maxMessage = 4000, maxSize = 16 << 20

	/// Nil when there is no report to read: the run ended before writing one.
	public static func failures(of command: ProjectRun.Command, report: URL, root: URL) -> [TestFailure]? {
		guard let suite = command.suite, let file = try? FileHandle(forReadingFrom: report) else { return nil }
		defer { try? file.close() }
		if suite == .go {
			// The end of a very long output has the results.
			let size = (try? file.seekToEnd()) ?? 0
			try? file.seek(toOffset: size > UInt64(maxSize) ? size - UInt64(maxSize) : 0)
		}
		guard var data = try? file.read(upToCount: maxSize) ?? Data() else { return nil }
		// A report written in a container names the files as they are there.
		if let container = command.container {
			data = Data(container.hostText(String(decoding: data, as: UTF8.self)).utf8)
		}
		switch suite {
		case .go: return go(String(decoding: data, as: UTF8.self), directory: command.directory, root: root)
		case .phpunit, .tester: return junit(data, directory: command.directory, root: root)
		case .vitest: return vitest(data, directory: command.directory, root: root)
		}
	}

	private static func failure(_ name: String, _ message: String, _ location: (URL, Int)?) -> TestFailure {
		TestFailure(name: name, message: String(message.prefix(maxMessage)), file: location?.0, line: location?.1)
	}

	/// The file as a path under `root` (the report may name it through a symbolic link).
	static func projectFile(_ path: String, in directory: URL, root: URL) -> URL? {
		let named = path.hasPrefix("/") ? URL(fileURLWithPath: path) : directory.appendingPathComponent(path)
		let url = named.resolvingSymlinksInPath()
		let base = root.resolvingSymlinksInPath().path + "/"
		guard url.path.hasPrefix(base) else { return nil }
		var isDirectory: ObjCBool = false
		guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return nil }
		return root.appendingPathComponent(String(url.path.dropFirst(base.count)))
	}

	// MARK: JUnit

	static func junit(_ data: Data, directory: URL, root: URL) -> [TestFailure]? {
		let reader = JUnitReader()
		let parser = XMLParser(data: data)
		parser.delegate = reader
		guard parser.parse() else { return nil }
		return reader.cases.prefix(maxFailures).map { found in
			if let file = found.file { return phpunit(found, file: file, directory: directory, root: root) }
			return tester(found, directory: directory, root: root)
		}
	}

	/// PHPUnit: the text of the failure ends with the places as `path:line` lines.
	private static func phpunit(_ found: JUnitReader.Case, file: String, directory: URL, root: URL) -> TestFailure {
		let type = found.type.split { $0 == "\\" || $0 == "." }.last.map(String.init)
		let name = type.map { $0 + "::" + found.name } ?? found.name
		var lines = found.text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
		if lines.first?.hasSuffix("::" + found.name) == true { lines.removeFirst() }
		let places = lines.compactMap { line -> (String, Int)? in
			guard let match = line.wholeMatch(of: #/(\/.+):(\d+)/#), let number = Int(match.2) else { return nil }
			return (String(match.1), number)
		}
		// The line in the test file first, else the first place in the project.
		let ordered = places.filter { $0.0 == file } + places.filter { $0.0 != file }
		let location = ordered.lazy.compactMap { place in
			projectFile(place.0, in: directory, root: root).map { ($0, place.1) }
		}.first ?? projectFile(file, in: directory, root: root).map { ($0, found.line ?? 1) }
		return failure(name, lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), location)
	}

	/// Nette Tester: the name is the file with its arguments, and the message (one line in an
	/// attribute) names places as `in dir/file.phpt(12)` with a shortened path.
	private static func tester(_ found: JUnitReader.Case, directory: URL, root: URL) -> TestFailure {
		var path = found.name
		if let end = path.firstRange(of: #/\.php[t]? /#) { path = String(path[..<end.upperBound].dropLast()) }
		let url = projectFile(path, in: directory, root: root)
		var message = found.text.trimmingCharacters(in: .whitespacesAndNewlines)
		var line: Int?
		if let url {
			let ending = "/" + url.lastPathComponent
			for match in message.matches(of: #/\bin (\S+)\((\d+)\)/#) where ("/" + match.1).hasSuffix(ending) {
				line = Int(match.2)
				message = String(message[..<match.range.lowerBound]).trimmingCharacters(in: .whitespaces)
				break
			}
		}
		let prefix = root.path + "/"
		let name = found.name.hasPrefix(prefix) ? String(found.name.dropFirst(prefix.count)) : found.name
		return failure(name, message, url.map { ($0, line ?? 1) })
	}

	/// Vitest: the class is the file, the text says the message twice and ends with the places as ` ❯ path:line:column`.
	static func vitest(_ data: Data, directory: URL, root: URL) -> [TestFailure]? {
		let reader = JUnitReader()
		let parser = XMLParser(data: data)
		parser.delegate = reader
		guard parser.parse() else { return nil }
		return reader.cases.prefix(maxFailures).map { found in
			var lines = found.text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
			if let first = lines.first, !first.isEmpty, let again = lines.dropFirst().firstIndex(where: { $0.hasSuffix(first) }) { lines.removeSubrange(..<again) }
			var places: [(path: String, line: Int)] = []
			lines.removeAll { line in
				guard line.hasPrefix(" ❯ ") else { return false }
				if let match = line.firstMatch(of: #/(\S+):(\d+):\d+$/#), let number = Int(match.2) { places.append((String(match.1), number)) }
				return true
			}
			let ordered = places.filter { $0.path == found.type } + places
			let location = ordered.lazy.compactMap { place in projectFile(place.path, in: directory, root: root).map { ($0, place.line) } }.first
				?? projectFile(found.type, in: directory, root: root).map { ($0, 1) }
			return failure(found.name, lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), location)
		}
	}

	private final class JUnitReader: NSObject, XMLParserDelegate {
		struct Case {
			var name = "", type = "", text = ""
			var file: String?
			var line: Int?
		}

		/// The failed test cases.
		var cases: [Case] = []
		private var current: Case?
		private var failed = false, inFailure = false

		func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
		            qualifiedName: String?, attributes: [String: String]) {
			switch element {
			case "testcase":
				current = Case(name: attributes["name"] ?? "", type: attributes["class"] ?? attributes["classname"] ?? "",
				               file: attributes["file"], line: attributes["line"].flatMap { Int($0) })
				failed = false
			case "failure", "error":
				// A test with several keeps the first.
				guard current != nil, !failed else { return }
				failed = true
				inFailure = true
				current?.text = attributes["message"] ?? ""
			default:
				break
			}
		}

		func parser(_ parser: XMLParser, foundCharacters string: String) {
			if inFailure, (current?.text.utf8.count ?? 0) < TestReport.maxMessage * 4 { current?.text += string }
		}

		func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
			switch element {
			case "failure", "error":
				inFailure = false
			case "testcase":
				if failed, let current, cases.count < TestReport.maxFailures { cases.append(current) }
				current = nil
			default:
				break
			}
		}
	}

	// MARK: go test

	/// The output of `go test` without `-v`: results of one package at a time, each closed by
	/// an `ok` or `FAIL` line with its import path.
	static func go(_ output: String, directory: URL, root: URL) -> [TestFailure] {
		var reader = GoReader()
		let plain = output.replacing(#/\x1B\[[0-9;?]*[A-Za-z]/#, with: "")
			// A terminal ends lines with CR LF, which is one character.
			.replacing("\r\n", with: "\n").replacing("\r", with: "")
		let base = GoModules.base(of: directory, root: root)
		let module = GoModules.name(base)
		var result: [TestFailure] = []
		func close(package: String?, passed: Bool = false) {
			var folder = directory
			if let package, let module {
				if package == module {
					folder = base
				} else if package.hasPrefix(module + "/") {
					folder = base.appendingPathComponent(String(package.dropFirst(module.count + 1)))
				}
			}
			// What a passed package printed is not a failure. Compiler errors of another may precede it.
			let found = reader.take().filter { !passed || $0.isBuild }
			for test in found {
				// A test that failed only through its subtests says nothing itself.
				if test.message.isEmpty, found.contains(where: { $0.name.hasPrefix(test.name + "/") }) { continue }
				let location = test.place.flatMap { place in
					// Compiler paths start at the directory of the command, test logs at the package.
					projectFile(place.path, in: test.isBuild ? directory : folder, root: root).map { ($0, place.line) }
				}
				if result.count < maxFailures { result.append(failure(test.name, test.message.joined(separator: "\n"), location)) }
			}
		}
		for line in plain.split(separator: "\n", omittingEmptySubsequences: false) {
			if let match = line.prefixMatch(of: #/(ok  |FAIL)\t(\S+)/#) {
				close(package: String(match.2), passed: match.1 != "FAIL")
			} else {
				reader.read(line, root: root)
			}
		}
		close(package: nil)
		return result
	}

	private struct GoReader {
		struct Test {
			var name: String
			/// Spaces before its `--- FAIL:`.
			var indent = 0
			var message: [String] = []
			var place: (path: String, line: Int)?
			var isBuild = false
		}

		private var tests: [Test] = []
		/// The test the following lines belong to.
		private var current: Int?
		/// After a `# package` line, where the compiler reports.
		private var building = false
		/// The place is in a panic's stack, which names the innermost frame first.
		private var inPanic = false

		mutating func take() -> [Test] {
			defer { self = GoReader() }
			return tests
		}

		mutating func read(_ line: Substring, root: URL) {
			if line.hasPrefix("# ") {
				building = true
				current = nil
			} else if let match = line.wholeMatch(of: #/( *)--- FAIL: (\S+).*/#) {
				building = false
				inPanic = false
				current = tests.count
				tests.append(Test(name: String(match.2), indent: match.1.count))
			} else if line.hasPrefix("panic: ") {
				building = false
				inPanic = true
				// Without a `--- FAIL:` line, as after a timeout.
				if current == nil {
					current = tests.count
					tests.append(Test(name: "panic"))
				}
				if let current { tests[current].message.append(String(line)) }
			} else if building, let match = line.wholeMatch(of: #/(\S.*?\.go):(\d+)(?::\d+)?: (.*)/#), let number = Int(match.2) {
				tests.append(Test(name: String(match.1), message: [String(match.3)], place: (String(match.1), number),
				                  isBuild: true))
			} else if let current, inPanic {
				guard tests[current].place == nil, let match = line.wholeMatch(of: #/\t(\/.+\.go):(\d+)(?: .*)?/#),
				      let number = Int(match.2), TestReport.projectFile(String(match.1), in: root, root: root) != nil else { return }
				tests[current].place = (String(match.1), number)
			} else if let current, line.prefix(while: { $0 == " " }).count >= tests[current].indent + 4 {
				let text = line.drop { $0 == " " }
				if let match = text.wholeMatch(of: #/(\S+\.go):(\d+): (.*)/#), let number = Int(match.2) {
					// The last place: logs come before the error that ends a test.
					tests[current].place = (String(match.1), number)
					tests[current].message.append(String(match.3))
				} else if !tests[current].message.isEmpty {
					tests[current].message.append(String(text))
				}
			}
		}
	}
}
