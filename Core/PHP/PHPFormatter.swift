import Foundation

/// Formatting by DressCode or PHP CS Fixer. Both run code of the project (configuration,
/// custom rules), so callers start them only for a trusted project.
nonisolated public enum PHPFormatter {
	public enum Tool: Sendable, Equatable { case dressCode, csFixer }

	public struct Plan: Sendable, Equatable {
		public let tool: Tool
		public let binary: String
		/// The project's configuration file. Without one the code is formatted by PSR-12.
		public let configuration: String?
	}

	public enum Failure: Error, Equatable {
		/// The formatter could not start, did not finish in time or returned nothing.
		case noResult
		/// The formatter could not process the file (usually a syntax error).
		case unprocessed
		/// What the formatter said instead of formatting.
		case output(String)
	}

	/// In the order the tools look for them.
	static let dressCodeConfigurations = ["dresscode.neon", "dresscode.php", "dresscode.neon.dist", "dresscode.php.dist"]
	static let csFixerConfigurations = [".php-cs-fixer.php", ".php-cs-fixer.dist.php"]
	static let maxOutput = 64 << 20

	/// The configuration file of the project and the tool it is for.
	public static func configuration(in root: URL) -> (tool: Tool, name: String)? {
		func first(_ names: [String]) -> String? {
			names.first { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }
		}
		return first(dressCodeConfigurations).map { (.dressCode, $0) } ?? first(csFixerConfigurations).map { (.csFixer, $0) }
	}

	/// The tool the project is configured for, else any installed one, nil when it is missing.
	public static func plan(root: URL, which: (String) -> String?) -> Plan? {
		/// The project's own copy, else the installed one.
		func binary(_ tool: Tool) -> String? {
			let name = tool == .dressCode ? "dresscode" : "php-cs-fixer"
			var own = ["vendor/bin/" + name]
			if tool == .csFixer { own.append("tools/php-cs-fixer/vendor/bin/php-cs-fixer") }
			return own.map { root.appendingPathComponent($0).path }.first { FileManager.default.isExecutableFile(atPath: $0) }
				?? which(name)
		}
		func plan(_ tool: Tool, _ configuration: String?) -> Plan? {
			binary(tool).map { Plan(tool: tool, binary: $0, configuration: configuration) }
		}
		if let (tool, name) = configuration(in: root) { return plan(tool, name) }
		return plan(.csFixer, nil) ?? plan(.dressCode, nil)
	}

	/// The formatted `text` of `file`, nil when the file is to stay as it is. On save only a
	/// configured project is formatted, and only the files its configuration covers. Waits for
	/// the tool, so call it off the main thread.
	public static func format(_ text: String, file: URL, plan: Plan, root: URL, environment: [String: String],
	                          onSave: Bool, container: PHPContainer? = nil, timeout: TimeInterval) -> Result<String?, Failure> {
		if onSave, plan.configuration == nil { return .success(nil) }
		let deadline = Date(timeIntervalSinceNow: timeout)
		func run(_ arguments: [String], input: Data? = nil) -> ToolProcess.Output? {
			let program = container?.docker ?? plan.binary
			let all = container?.arguments(plan.binary, arguments, terminal: false) ?? arguments
			return ToolProcess.run(program, all, environment: environment, directory: root, input: input,
			                       timeout: max(deadline.timeIntervalSinceNow, 0), limit: maxOutput)
		}
		func said(_ output: ToolProcess.Output) -> Failure {
			var message = String(decoding: output.stderr.isEmpty ? output.stdout : output.stderr, as: UTF8.self)
			if let container { message = container.hostText(message) }
			// The reason is at the end, after the banner and warnings.
			return .output(String(message.trimmingCharacters(in: .whitespacesAndNewlines).suffix(1000)))
		}
		switch plan.tool {
		case .dressCode:
			var arguments = ["fix"]
			if plan.configuration == nil { arguments += ["--use", "psr12"] }
			if onSave { arguments.append("--skip-excluded") }
			arguments += ["--stdin", file.path]
			guard let output = run(arguments, input: Data(text.utf8)) else { return .failure(.noResult) }
			guard output.status == 0 else { return .failure(said(output)) }
			if output.stdout.isEmpty, !text.isEmpty { return .failure(.noResult) }
			return .success(normalized(output.stdout))
		case .csFixer:
			if onSave, let configuration = plan.configuration {
				guard let output = run(["list-files", "--config", root.appendingPathComponent(configuration).path]) else {
					return .failure(.noResult)
				}
				guard output.status == 0 else { return .failure(said(output)) }
				let listed = String(decoding: output.stdout, as: UTF8.self)
				guard let relative = relativePath(file, in: root), isListed(relative, in: listed) else { return .success(nil) }
			}
			// The tool rewrites files, so it gets a copy of the text, a container sees only the project.
			let base = container == nil ? FileManager.default.temporaryDirectory : root.appendingPathComponent(".minoride")
			let folder = TemporaryFiles.url(in: base)
			let copy = folder.appendingPathComponent(file.lastPathComponent)
			defer { try? FileManager.default.removeItem(at: folder) }
			do {
				try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
				                                        attributes: [.posixPermissions: 0o700])
				try Data(text.utf8).write(to: copy)
			} catch {
				return .failure(.output(error.localizedDescription))
			}
			// A container can replace the copy or its folder with a link to a file of this Mac.
			guard let folderID = BoundedRead.folderID(folder) else { return .failure(.noResult) }
			// Paths are arguments of their own, so that a container path replaces them.
			let rules = plan.configuration.map { ["--config", root.appendingPathComponent($0).path] } ?? ["--rules=@PSR12"]
			let options = ["--using-cache=no", "--no-interaction", "--no-ansi", "--show-progress=none", "--path-mode=override"]
			guard let output = run(["fix"] + rules + options + [copy.path]) else { return .failure(.noResult) }
			guard output.status == 0 else { return .failure(said(output)) }
			// A file that does not parse still ends with success.
			if String(decoding: output.stderr + output.stdout, as: UTF8.self).contains("were not fixed due to errors") {
				return .failure(.unprocessed)
			}
			guard let data = BoundedRead.data(named: copy.lastPathComponent, in: folder, id: folderID,
			                                  limit: max(4 * text.utf8.count, 1 << 20)) else { return .failure(.noResult) }
			return .success(normalized(data))
		}
	}

	/// The editor's text has "\n" line endings and no byte order mark.
	private static func normalized(_ data: Data) -> String {
		var text = String(decoding: data, as: UTF8.self)
		if text.unicodeScalars.first == "\u{FEFF}" { text.unicodeScalars.removeFirst() }
		return text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
	}

	private static func relativePath(_ file: URL, in root: URL) -> String? {
		let base = root.standardizedFileURL.path + "/", path = file.standardizedFileURL.path
		return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : nil
	}

	/// Whether the output of `list-files` (shell-quoted paths from the project) names the file.
	static func isListed(_ path: String, in output: String) -> Bool {
		output.contains("'./" + path.replacingOccurrences(of: "'", with: "'\\''") + "'")
	}

	/// Replacements of whole lines turning `old` into `new`, so that carets and folds outside
	/// the changed lines stay.
	public static func edits(from old: String, to new: String) -> [(Range<Int>, String)] {
		func lines(_ text: String) -> [ArraySlice<UInt8>] {
			var result: [ArraySlice<UInt8>] = []
			let bytes = Array(text.utf8)
			var start = 0
			for (index, byte) in bytes.enumerated() where byte == UInt8(ascii: "\n") {
				result.append(bytes[start...index])
				start = index + 1
			}
			if start < bytes.count { result.append(bytes[start...]) }
			return result
		}
		let a = lines(old), b = lines(new)
		var edits: [(Range<Int>, String)] = []
		var offset = 0
		// The changes between two equal runs make one replacement.
		var open: (start: Int, text: [UInt8])?
		func close() {
			if let open { edits.append((open.start..<offset, String(decoding: open.text, as: UTF8.self))) }
			open = nil
		}
		for run in LineDiff.diff(a, b) {
			let length = a[run.old].reduce(0) { $0 + $1.count }
			if run.kind == .equal {
				close()
			} else {
				if open == nil { open = (offset, []) }
				for line in b[run.new] { open?.text += line }
			}
			offset += length
		}
		close()
		return edits
	}
}
