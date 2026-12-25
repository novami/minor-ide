import Foundation

/// oxlint, run over saved JavaScript, TypeScript and Vue files. It is the one installed in the project, whose
/// configuration can load plugins, so only for a trusted project.
nonisolated public enum Oxlint {
	public static let source = "oxlint"

	public static func isConfigured(_ root: URL) -> Bool { !NodePackage.all(with: source, in: root).isEmpty }

	static func accepts(_ path: String) -> Bool { NodePackage.scripts.contains((path as NSString).pathExtension.lowercased()) && !path.contains("/node_modules/") }

	/// Checks the files (relative to the project), what the script of each package checks when empty.
	/// Waits for the tool, so call it off the main thread.
	public static func analyse(_ files: [String], root: URL, environment: [String: String], timeout: TimeInterval,
	                           cancel: CancelToken? = nil) -> Result<PHPStan.Report, PHPStan.Failure> {
		var work: [NodePackage: [String]] = [:]
		if files.isEmpty {
			for package in NodePackage.all(with: source, in: root) { work[package] = [] }
		} else {
			for file in files.map(root.appendingPathComponent) where FileManager.default.fileExists(atPath: file.path) {
				if let package = NodePackage.having(source, near: file, in: root) { work[package, default: []].append(file.path) }
			}
		}
		var result = PHPStan.Report()
		for (package, files) in work.sorted(by: { $0.key.folder.path < $1.key.folder.path }) {
			let arguments = arguments(of: package) + files, program = package.program(source).path
			let output: ToolProcess.Output?
			if package.isInstalledForLinux {
				switch package.container(in: root, environment: environment) {
				case .success(let container):
					output = ToolProcess.run(container.docker, container.arguments(program, arguments, terminal: false), environment: environment,
					                         directory: package.folder, timeout: timeout, limit: PHPStan.maxOutput, cancel: cancel)
				case .failure(let failure): return .failure(.output(failure.message))
				}
			} else {
				output = ToolProcess.run(program, arguments, environment: environment, directory: package.folder, timeout: timeout, limit: PHPStan.maxOutput, cancel: cancel)
			}
			guard let output else { return .failure(.noResult) }
			guard let found = report(output.stdout, folder: package.name(in: root)) else {
				let said = String(decoding: output.stderr + output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
				return .failure(.output(String(said.prefix(1000))))
			}
			result.files.merge(found) { $0 + $1 }
		}
		return .success(result)

		func arguments(of package: NodePackage) -> [String] {
			var given = package.arguments(ofScriptFor: source) ?? []
			given.removeAll { $0.hasPrefix("--fix") || $0.hasPrefix("--format") }
			if let at = given.firstIndex(of: "-f") { given.removeSubrange(at..<min(at + 2, given.count)) }
			if !files.isEmpty {
				// Of the script only its configuration: the rest names other files.
				let at = given.firstIndex { $0 == "-c" || $0 == "--config" }
				given = at.map { Array(given[$0..<min($0 + 2, given.count)]) } ?? given.filter { $0.hasPrefix("--config=") }
			}
			// A container may not see the `.gitignore` of the project.
			return ["--format=json", "--ignore-pattern=**/node_modules/**"] + given
		}
	}

	/// The problems by path relative to the project, nil when the output is something else.
	static func report(_ data: Data, folder: String) -> [String: [PHPStan.Problem]]? {
		// It may say something in words first.
		guard let start = data.firstIndex(of: UInt8(ascii: "{")),
		      let object = try? JSONSerialization.jsonObject(with: data[start...]) as? [String: Any],
		      let found = object["diagnostics"] as? [[String: Any]] else { return nil }
		var files: [String: [PHPStan.Problem]] = [:]
		for one in found {
			guard let message = one["message"] as? String, let path = one["filename"] as? String,
			      !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { continue }
			let span = (one["labels"] as? [[String: Any]])?.first?["span"] as? [String: Any]
			let help = (one["help"] as? String).map { "\n" + $0 } ?? ""
			var problem = PHPStan.Problem(line: max(span?["line"] as? Int ?? 1, 1), message: message + help, identifier: one["code"] as? String)
			problem.isError = one["severity"] as? String == "error"
			if let offset = span?["offset"] as? Int, let length = span?["length"] as? Int, offset >= 0, length > 0 { problem.range = offset..<offset + length }
			files[(folder.isEmpty ? "" : folder + "/") + path, default: []].append(problem)
		}
		return files
	}
}
