import Foundation

/// A folder with a `package.json` and the tools installed in it. They run by the Node of this Mac or, when the
/// packages were installed in a container, by that of the Compose service which mounts the folder.
nonisolated public struct NodePackage: Hashable, Sendable {
	public let folder: URL

	public init(folder: URL) { self.folder = folder }

	static let scripts: Set<String> = ["js", "mjs", "cjs", "jsx", "ts", "mts", "cts", "tsx", "vue"]

	/// Menus ask often, so only so many folders are read.
	private static let maxDepth = 3, maxFolders = 200
	private static let skipped: Set<String> = ["vendor", "node_modules", "dist", "build", "temp", "log"]

	/// The packages of a project that have the tool, the project's own first.
	static func all(with tool: String, in root: URL) -> [NodePackage] {
		var found: [NodePackage] = [], level = [root], read = 0
		for depth in 0..<maxDepth {
			var next: [URL] = []
			for folder in level where read < maxFolders {
				read += 1
				let package = NodePackage(folder: folder)
				if package.has(tool) { found.append(package) }
				guard depth + 1 < maxDepth else { continue }
				let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? []
				// A symbolic link is no directory here, so it cannot lead out of the project.
				next += items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true && !skipped.contains($0.lastPathComponent) }
					.map { folder.appendingPathComponent($0.lastPathComponent) }
			}
			level = next.sorted { $0.path < $1.path }
		}
		return found
	}

	/// The nearest package above a file that has the tool.
	static func having(_ tool: String, near file: URL, in root: URL) -> NodePackage? {
		TypeScriptServer.nearest(["node_modules/.bin/" + tool], to: file, in: root).map {
			NodePackage(folder: $0.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
		}
	}

	func has(_ tool: String) -> Bool { FileManager.default.fileExists(atPath: program(tool).path) }

	func program(_ tool: String) -> URL { folder.appendingPathComponent("node_modules/.bin/" + tool) }

	/// Relative to the project, empty for the project itself.
	func name(in root: URL) -> String { String(folder.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count + 1)) }

	/// Whether the packages with programs of their own are there for Linux only, as npm in a container installs them.
	public var isInstalledForLinux: Bool {
		let modules = folder.appendingPathComponent("node_modules")
		func names(_ folder: URL) -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] }
		let top = names(modules)
		let all = top + top.filter { $0.hasPrefix("@") }.flatMap { names(modules.appendingPathComponent($0)) }
		return all.contains { $0.contains("linux-") } && !all.contains { $0.contains("darwin-") }
	}

	/// The service whose Node knows the folder. Of several a running one, then one named like it.
	/// Asks Docker, so call it off the main thread.
	public func container(in root: URL, environment: [String: String]) -> Result<PHPContainer, DockerFailure> {
		guard let docker = Self.find("docker", environment) else { return .failure(DockerFailure(Strings.docker.notInstalled)) }
		return DockerTool(path: docker, environment: environment).composeServices(root).flatMap { services in
			let usable = services.enumerated().compactMap { at, service in
				PHPContainer(docker: docker, service: service, root: folder).map { (container: $0, order: Self.order(service), at: at) }
			}
			return usable.min { ($0.order, $0.at) < ($1.order, $1.at) }.map { .success($0.container) }
				?? .failure(DockerFailure(Strings.docker.nodeNoService(folder: folder.lastPathComponent)))
		}
	}

	private static func order(_ service: Compose.Service) -> Int {
		let isNamed = ["node", "front", "web", "vite", "client", "js"].contains { service.name.lowercased().contains($0) }
		return (service.isRunning ? 0 : 2) + (isNamed ? 0 : 1)
	}

	static func find(_ program: String, _ environment: [String: String]) -> String? {
		(environment["PATH"] ?? "").split(separator: ":").map { $0 + "/" + program }.first(where: FileManager.default.isExecutableFile)
	}

	// MARK: Coverage

	/// The package Vitest measures with and how to add it, nil when it is there. The project may be a part of a larger one,
	/// whose packages are above.
	func missingCoverage(in root: URL) -> (package: String, program: String, arguments: [String])? {
		let place = folder.appendingPathComponent("package.json")
		let providers = ["v8", "istanbul"].map { "@vitest/coverage-" + $0 }
		guard TypeScriptServer.nearest(providers.map { "node_modules/" + $0 + "/package.json" }, to: place, in: root) == nil else { return nil }
		let settings = ["vitest.config", "vite.config"].flatMap { name in ["ts", "mts", "js", "mjs", "cjs", "cts"].map { name + "." + $0 } }
		let usesIstanbul = settings.contains { BoundedRead.text(folder.appendingPathComponent($0))?.contains(#/provider:\s*['"]istanbul['"]/#) == true }
		let package = providers[usesIstanbul ? 1 : 0]
		// Vitest takes only the one of its own version.
		let version = TypeScriptServer.nearest(["node_modules/vitest/package.json"], to: place, in: root).flatMap { BoundedRead.data($0, limit: 1 << 20) }
			.flatMap { (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["version"] as? String }
			.flatMap { $0.wholeMatch(of: #/\d[\w.+-]*/#) == nil ? nil : $0 }
		let named = package + (version.map { "@" + $0 } ?? "")
		let locks = [("pnpm-lock.yaml", "pnpm", ["add", "--save-dev"]), ("yarn.lock", "yarn", ["add", "--dev"]), ("bun.lock", "bun", ["add", "--dev"]), ("bun.lockb", "bun", ["add", "--dev"])]
		let lock = TypeScriptServer.nearest(["package-lock.json"] + locks.map(\.0), to: place, in: root)?.lastPathComponent
		let tool = locks.first { $0.0 == lock } ?? ("", "npm", ["install", "--save-dev"])
		return (package, tool.1, tool.2 + [named])
	}

	/// The arguments that a script of `package.json` gives to the tool, nil when none starts it plainly.
	func arguments(ofScriptFor tool: String) -> [String]? {
		guard let data = BoundedRead.data(folder.appendingPathComponent("package.json"), limit: 1 << 20),
		      let scripts = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["scripts"] as? [String: String] else { return nil }
		return scripts.sorted { ($0.key.count, $0.key) < ($1.key.count, $1.key) }.lazy.map(\.value).first { script in
			(script == tool || script.hasPrefix(tool + " ")) && !script.contains { "&|;<>$`\"'()*".contains($0) }
		}?.split(separator: " ").dropFirst().map(String.init)
	}
}
