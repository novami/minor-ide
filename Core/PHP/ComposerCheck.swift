import Foundation

/// Asks Composer which locked packages have known vulnerabilities, are abandoned or have a newer version.
/// Composer sends their names to the repositories of the project, so this runs only when the user asks.
/// Plugins and scripts of the project stay off.
nonisolated enum ComposerCheck {
	static let source = "Composer"
	static let file = "composer.json", lock = "composer.lock"

	static func isConfigured(_ root: URL) -> Bool {
		[file, lock].allSatisfy { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }
	}

	/// Waits for the tool, so call it off the main thread.
	static func analyse(binary: String, root: URL, environment: [String: String], container: PHPContainer?, timeout: TimeInterval,
	                    cancel: CancelToken? = nil) -> Result<PHPStan.Report, PHPStan.Failure> {
		let commands = [["audit", "--locked"], ["outdated", "--locked", "--direct"]].map {
			$0 + ["--format=json", "--no-interaction", "--no-ansi", "--no-plugins", "--no-scripts"]
		}
		let outputs = OutputBox()
		// Both wait for the network.
		DispatchQueue.concurrentPerform(iterations: commands.count) { at in
			let arguments = container?.arguments(binary, commands[at], terminal: false) ?? commands[at]
			outputs[at] = ToolProcess.run(container?.docker ?? binary, arguments, environment: environment, directory: root, timeout: timeout,
			                              limit: PHPStan.maxOutput, cancel: cancel)
		}
		guard let audit = outputs[0], let outdated = outputs[1] else { return .failure(.noResult) }
		// The status of an audit tells what it found.
		guard let found = object(audit.stdout), found["advisories"] != nil else { return .failure(.output(said(audit))) }
		guard outdated.status == 0, let versions = object(outdated.stdout) else { return .failure(.output(said(outdated))) }
		let text = BoundedRead.data(root.appendingPathComponent(file)).map { [UInt8]($0) } ?? []
		let problems = problems(audit: found, outdated: versions, in: text)
		return .success(PHPStan.Report(files: problems.isEmpty ? [:] : [file: problems]))
	}

	private final class OutputBox: @unchecked Sendable {
		private let lock = NSLock()
		private var outputs: [Int: ToolProcess.Output] = [:]
		subscript(at: Int) -> ToolProcess.Output? {
			get { lock.withLock { outputs[at] } }
			set { lock.withLock { outputs[at] = newValue } }
		}
	}

	private static func said(_ output: ToolProcess.Output) -> String {
		String(String(decoding: output.stderr + output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).prefix(1000))
	}

	/// A warning may stand before the JSON.
	private static func object(_ data: Data) -> [String: Any]? {
		guard let start = data.firstIndex(of: UInt8(ascii: "{")) else { return nil }
		return try? JSONSerialization.jsonObject(with: data[start...]) as? [String: Any]
	}

	/// At the line that requires the package, one installed through another at the line of `require`.
	static func problems(audit: [String: Any], outdated: [String: Any], in source: [UInt8]) -> [PHPStan.Problem] {
		let (lines, other) = requirements(in: source)
		func place(_ package: String) -> (line: Int, name: String) {
			lines[package.lowercased()].map { ($0, package) } ?? (other, Strings.composer.indirect(package: package))
		}
		var problems: [PHPStan.Problem] = []
		// Nothing found is an empty array instead of an object.
		for (package, value) in audit["advisories"] as? [String: Any] ?? [:] {
			// Numbers become keys when some advisories are ignored.
			let list = value as? [[String: Any]] ?? (value as? [String: Any])?.values.compactMap { $0 as? [String: Any] } ?? []
			let (line, name) = place(package)
			for advisory in list {
				let title = advisory["title"] as? String ?? "", severity = advisory["severity"] as? String
				problems.append(PHPStan.Problem(line: line, message: Strings.composer.vulnerable(package: name, title: title) + (severity.map { " (\($0))" } ?? ""),
				                                identifier: advisory["cve"] as? String ?? advisory["advisoryId"] as? String))
			}
		}
		for (package, value) in audit["abandoned"] as? [String: Any] ?? [:] {
			let (line, name) = place(package)
			let message = (value as? String).map { Strings.composer.replaced(package: name, replacement: $0) } ?? Strings.composer.abandoned(package: name)
			problems.append(PHPStan.Problem(line: line, message: message, identifier: nil, isNote: true))
		}
		for package in (outdated["locked"] ?? outdated["installed"]) as? [[String: Any]] ?? [] {
			guard let name = package["name"] as? String, let version = package["version"] as? String, let latest = package["latest"] as? String,
			      ["semver-safe-update", "update-possible"].contains(package["latest-status"] as? String) else { continue }
			problems.append(PHPStan.Problem(line: place(name).line, message: Strings.composer.outdated(package: name, version: version, latest: latest),
			                                identifier: nil, isNote: true))
		}
		return problems.sorted { ($0.line, $0.isNote ? 1 : 0, $0.message) < ($1.line, $1.isNote ? 1 : 0, $1.message) }
	}

	/// The lines of the required packages, and the one of `require` for the rest.
	private static func requirements(in source: [UInt8]) -> (packages: [String: Int], other: Int) {
		var packages: [String: Int] = [:], other = 1
		guard case .map(let entries)? = DataParser.parse(source, yaml: false).documents.first?.value else { return (packages, other) }
		func line(_ offset: Int) -> Int { source[..<offset].count { $0 == 0x0A } + 1 }
		for entry in entries where ["require", "require-dev"].contains(entry.key) {
			if entry.key == "require" { other = line(entry.keyRange.lowerBound) }
			guard case .map(let required) = entry.value.value else { continue }
			for one in required { packages[one.key.lowercased()] = line(one.keyRange.lowerBound) }
		}
		return (packages, other)
	}
}
