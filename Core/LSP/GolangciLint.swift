import Foundation

/// golangci-lint, run over the packages of saved Go files. Like the project's own code it is started
/// only for a trusted project: its configuration can name plugins to load.
nonisolated public enum GolangciLint {
	public static let source = "golangci-lint"
	static let configurations = [".golangci.yml", ".golangci.yaml", ".golangci.toml", ".golangci.json"]

	public static func isConfigured(_ root: URL) -> Bool {
		hasConfiguration("", root) || GoModules.folders(root).contains { hasConfiguration($0, root) }
	}

	private static func hasConfiguration(_ folder: String, _ root: URL) -> Bool {
		let url = folder.isEmpty ? root : root.appendingPathComponent(folder)
		return configurations.contains { FileManager.default.fileExists(atPath: url.appendingPathComponent($0).path) }
	}

	/// Checks the packages in `folders` (relative, "" for the project's own), all of them when empty.
	/// Waits for the tool, so call it off the main thread.
	public static func analyse(_ folders: [String], binary: String, root: URL, environment: [String: String], timeout: TimeInterval,
	                           cancel: CancelToken? = nil) -> Result<PHPStan.Report, PHPStan.Failure> {
		func run(_ arguments: [String], in module: String = "") -> ToolProcess.Output? {
			let directory = module.isEmpty ? root : root.appendingPathComponent(module)
			return ToolProcess.run(binary, arguments, environment: environment, directory: directory, timeout: timeout, limit: PHPStan.maxOutput, cancel: cancel)
		}
		guard let version = run(["--version"]) else { return .failure(.noResult) }
		let isFirst = String(decoding: version.stdout, as: UTF8.self).contains(#/version v?1\./#)
		let format = isFirst ? ["--out-format", "json", "--print-issued-lines=false"] : ["--output.json.path", "stdout", "--show-stats=false"]
		var result = PHPStan.Report()
		// A run sees the packages of one module only.
		for (module, packages) in packages(folders, root: root).sorted(by: { $0.key < $1.key }) {
			guard let output = run(["run"] + format + ["--"] + packages, in: module) else { return .failure(.noResult) }
			// The first version names files from where it runs, later ones from the folder of the configuration.
			var base = module
			if !isFirst {
				while !base.isEmpty, !hasConfiguration(base, root) { base = (base as NSString).deletingLastPathComponent }
				if base.isEmpty, !hasConfiguration("", root) { base = module }
			}
			guard let report = report(output.stdout, root: root, base: base) else {
				let said = String(decoding: output.stderr + output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
				return .failure(.output(String(said.prefix(1000))))
			}
			result.general += report.general
			result.files.merge(report.files) { $0 + $1 }
		}
		return .success(result)
	}

	/// The arguments for each module, by its folder.
	static func packages(_ folders: [String], root: URL) -> [String: [String]] {
		if folders.isEmpty {
			let modules = GoModules.folders(root)
			return Dictionary(uniqueKeysWithValues: (modules.isEmpty ? [""] : modules).map { ($0, ["./..."]) })
		}
		return Dictionary(grouping: folders) { GoModules.folder(of: $0, root: root) ?? "" }.mapValues { folders in
			folders.map { folder in
				let module = GoModules.folder(of: folder, root: root) ?? ""
				let path = module.isEmpty ? folder : String(folder.dropFirst(module.count + 1))
				return path.isEmpty ? "." : "./" + path
			}
		}
	}

	/// The JSON report, nil when the output is something else. Text of other outputs may follow it.
	/// Relative paths in it start at the folder `base` of the project.
	static func report(_ data: Data, root: URL, base folder: String = "") -> PHPStan.Report? {
		guard let line = data.split(separator: 0x0A).first(where: { $0.first == UInt8(ascii: "{") }),
		      let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any], object.keys.contains("Issues") else { return nil }
		var report = PHPStan.Report()
		if let error = (object["Report"] as? [String: Any])?["Error"] as? String, !error.isEmpty { report.general = [error] }
		let bases = [root.standardizedFileURL.path, root.resolvingSymlinksInPath().path].map { $0 + "/" }
		for issue in object["Issues"] as? [[String: Any]] ?? [] {
			guard let text = issue["Text"] as? String, let position = issue["Pos"] as? [String: Any], var path = position["Filename"] as? String else { continue }
			if let base = bases.first(where: path.hasPrefix) {
				path = String(path.dropFirst(base.count))
			} else if !folder.isEmpty, !path.hasPrefix("/") {
				path = folder + "/" + path
			}
			guard !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { continue }
			// `SA1019: …` says more than the name of the linter.
			let code = text.prefixMatch(of: #/([A-Z]+\d+): /#).map { String($0.1) }
			let problem = PHPStan.Problem(line: max(position["Line"] as? Int ?? 1, 1), message: text, identifier: code ?? issue["FromLinter"] as? String)
			if report.files[path]?.contains(problem) != true { report.files[path, default: []].append(problem) }
		}
		return report
	}
}
