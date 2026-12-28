import Foundation

/// The PHP of a Compose service, used by a project instead of a PHP of this Mac: the tools
/// run through `docker compose exec` and see the project where the service mounts it.
nonisolated public struct PHPContainer: Equatable, Sendable {
	private static let key = "phpService"

	public let docker: String
	public let service: String
	/// The project folder on this Mac and in the container.
	public let root: URL
	public let directory: String
	/// Folders of this Mac and where the container has them, symbolic links resolved.
	private let mounts: [Compose.Mount]

	/// Nil when the service does not mount the project folder.
	public init?(docker: String, service: Compose.Service, root: URL) {
		let mounts = service.mounts.map { mount in
			var target = mount.target
			while target.count > 1, target.hasSuffix("/") { target.removeLast() }
			return Compose.Mount(source: Self.resolved(mount.source), target: target)
		}.filter { $0.target != "/" }
		guard let directory = Self.map(Self.resolved(root.path), in: mounts) else { return nil }
		self.docker = docker
		self.service = service.name
		self.root = root
		self.directory = directory
		self.mounts = mounts
	}

	private static func resolved(_ path: String) -> String {
		URL(fileURLWithPath: path).resolvingSymlinksInPath().path
	}

	/// `path` moved from the deepest mounted folder holding it.
	private static func map(_ path: String, in mounts: [Compose.Mount]) -> String? {
		let holding = mounts.filter { path == $0.source || path.hasPrefix($0.source + "/") }
		return holding.max { $0.source.count < $1.source.count }.map { $0.target + path.dropFirst($0.source.count) }
	}

	/// The folders of this Mac that the service sees, for Xdebug to name its files.
	public var pathMappings: [PathMapping] {
		var found = mounts.map { PathMapping(local: $0.source, remote: $0.target) }
		found.append(PathMapping(local: Self.resolved(root.path), remote: directory))
		return found
	}

	/// Where the container has a file of the project, nil when it does not.
	public func containerPath(_ path: String) -> String? {
		if path == root.path { return directory }
		guard path.hasPrefix(root.path + "/") else { return nil }
		// Only the folder is resolved: a link inside the project is the container's to follow.
		return Self.map(Self.resolved(root.path) + path.dropFirst(root.path.count), in: mounts)
	}

	/// `text` with the container's paths of mounted folders replaced by this Mac's.
	public func hostText(_ text: String) -> String {
		let base = Self.resolved(root.path)
		/// A path inside the project is named the way the project is.
		func named(_ path: String) -> String {
			path == base || path.hasPrefix(base + "/") ? root.path + path.dropFirst(base.count) : path
		}
		var hosts = [directory: root.path]
		for mount in mounts where hosts[mount.target] == nil { hosts[mount.target] = named(mount.source) }
		let targets = hosts.keys.sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern(for:))
		// A whole path or its beginning, never the middle of another one.
		let pattern = "(?<![A-Za-z0-9_./-])(?:" + targets.joined(separator: "|") + ")(?![A-Za-z0-9_.-])"
		guard let expression = try? NSRegularExpression(pattern: pattern) else { return text }
		let result = NSMutableString(string: text)
		for match in expression.matches(in: text, range: NSRange(location: 0, length: result.length)).reversed() {
			if let host = hosts[result.substring(with: match.range)] { result.replaceCharacters(in: match.range, with: host) }
		}
		return result as String
	}

	/// The arguments of `docker` that run `program` in the service. Without `terminal` the
	/// output comes as it is. `variables` are names only, `docker` takes the values from its own
	/// environment.
	public func arguments(_ program: String, _ arguments: [String], terminal: Bool, variables: [String] = []) -> [String] {
		["compose", "exec"] + (terminal ? [] : ["-T"]) + variables.flatMap { ["--env", $0] }
			+ ["--workdir", directory, service, containerPath(program) ?? program]
			+ arguments.map { containerPath($0) ?? $0 }
	}

	/// Moves a file the tools wrote in the container to this Mac. Waits for Docker.
	public func fetch(_ path: String, to file: URL, environment: [String: String]) {
		let tool = DockerTool(path: docker, environment: environment)
		let read = tool.run(arguments("cat", [path], terminal: false), in: root)
		if case .success(let data) = read { try? data.write(to: file) }
		remove(path, environment: environment)
	}

	/// Deletes a file or folder the tools wrote in the container. Waits for Docker.
	public func remove(_ path: String, environment: [String: String]) {
		let tool = DockerTool(path: docker, environment: environment)
		_ = tool.run(arguments("rm", ["-rf", path], terminal: false), in: root)
	}

	/// The service the project's `.minoride/local.json` names. Read it in trusted projects only.
	public static func selection(project: URL) -> String? {
		let name = (try? SettingsStoreFile.local(project).read())?[key] as? String
		return name.flatMap { $0.isEmpty || $0.hasPrefix("-") ? nil : $0 }
	}

	public static func save(_ service: String?, project: URL) throws {
		try SettingsStoreFile.local(project).write(service ?? "", for: key)
	}
}
