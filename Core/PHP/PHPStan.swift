import Foundation

/// Static analysis by the PHPStan of a project. It runs code of the project (bootstrap files,
/// extensions), so callers start it only for a trusted project.
nonisolated public enum PHPStan {
	public static let source = "PHPStan"
	/// The configuration files PHPStan finds by itself in the folder it runs in.
	static let configurations = ["phpstan.neon", "phpstan.neon.dist", "phpstan.dist.neon"]
	static let maxOutput = 64 << 20

	public struct Problem: Sendable, Equatable {
		/// 1-based.
		public let line: Int
		public let message: String
		public let identifier: String?
		/// Worth knowing, but nothing is wrong.
		public var isNote = false
		/// Worse than what the tool usually finds.
		public var isError = false
		/// The bytes of the file it is about, else the whole line.
		public var range: Range<Int>?
	}

	public struct Report: Sendable, Equatable {
		/// Problems by path relative to the project.
		public var files: [String: [Problem]] = [:]
		/// Problems not tied to a line (configuration, unmatched ignored errors).
		public var general: [String] = []
	}

	public enum Failure: Error, Equatable {
		/// PHPStan could not start, did not finish in time or wrote too much.
		case noResult
		/// What PHPStan said instead of a report.
		case output(String)
	}

	/// Whether the project asks for analysis by having a configuration file.
	public static func isConfigured(_ root: URL) -> Bool {
		configurations.contains { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }
	}

	/// The project's own PHPStan, else the installed one.
	public static func binary(root: URL, which: (String) -> String?) -> String? {
		let own = root.appendingPathComponent("vendor/bin/phpstan").path
		return FileManager.default.isExecutableFile(atPath: own) ? own : which("phpstan")
	}

	/// Analyses `files` (relative paths), or what the configuration lists when empty. Waits
	/// for the tool, so call it off the main thread.
	public static func analyse(_ files: [String], binary: String, root: URL, environment: [String: String],
	                           container: PHPContainer? = nil, timeout: TimeInterval,
	                           cancel: CancelToken? = nil) -> Result<Report, Failure> {
		var arguments = ["analyse", "--error-format=json", "--no-progress", "--no-interaction", "--no-ansi"]
		if !files.isEmpty { arguments += ["--"] + files.map { root.appendingPathComponent($0).path } }
		let program = container?.docker ?? binary
		if let container { arguments = container.arguments(binary, arguments, terminal: false) }
		guard let output = ToolProcess.run(program, arguments, environment: environment, directory: root,
		                                   timeout: timeout, limit: maxOutput, cancel: cancel) else { return .failure(.noResult) }
		// 1 means problems were found.
		if output.status == 0 || output.status == 1,
		   let report = report(output.stdout, root: root, host: container?.hostText) { return .success(report) }
		let said = String(decoding: output.stderr + output.stdout, as: UTF8.self)
		// Every asked file is excluded by the configuration.
		if said.contains("No files found to analyse") { return .success(Report()) }
		let text = said.trimmingCharacters(in: .whitespacesAndNewlines)
		return .failure(.output(String(text.prefix(1000))))
	}

	/// The report of `--error-format=json`, nil when the output is something else.
	static func report(_ data: Data, root: URL, host: ((String) -> String)? = nil) -> Report? {
		guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
		      object["totals"] != nil else { return nil }
		var report = Report()
		report.general = object["errors"] as? [String] ?? []
		let bases = [root.standardizedFileURL.path, root.resolvingSymlinksInPath().path].map { $0 + "/" }
		// An empty list is written as an array, not an object.
		for (key, value) in object["files"] as? [String: Any] ?? [:] {
			// A trait is reported once for each class using it: "path (in context of class A)".
			var path = key
			if let context = path.range(of: " (in context of ") { path = String(path[..<context.lowerBound]) }
			if let host { path = host(path) }
			guard let base = bases.first(where: path.hasPrefix),
			      let messages = (value as? [String: Any])?["messages"] as? [[String: Any]] else { continue }
			let relative = String(path.dropFirst(base.count))
			for entry in messages {
				guard let message = entry["message"] as? String else { continue }
				let problem = Problem(line: max(entry["line"] as? Int ?? 1, 1), message: message,
				                      identifier: entry["identifier"] as? String)
				if report.files[relative]?.contains(problem) != true { report.files[relative, default: []].append(problem) }
			}
		}
		return report
	}
}
