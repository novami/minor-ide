import Foundation

/// What a Docker command said when it failed.
nonisolated public struct DockerFailure: Error, Equatable, Sendable {
	public let message: String

	public init(_ message: String) { self.message = message }
}

/// The `docker` CLI of the user's active context. Compose reads files of the project, so
/// callers use it for a trusted project only. Every call waits for the tool: call it off the
/// main thread.
nonisolated public struct DockerTool: Sendable {
	public let path: String
	public let environment: [String: String]

	public init(path: String, environment: [String: String]) {
		self.path = path
		self.environment = environment
	}

	/// The version of the engine, a failure when it does not answer.
	public func engineVersion() -> Result<String, DockerFailure> {
		run(["version", "--format", "{{.Server.Version}}"], timeout: 15)
			.map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
	}

	/// The standard output of a command that succeeded.
	func run(_ arguments: [String], in directory: URL? = nil, timeout: TimeInterval = 30,
	         cancel: CancelToken? = nil) -> Result<Data, DockerFailure> {
		guard let output = ToolProcess.run(path, arguments, environment: environment, directory: directory,
		                                   timeout: timeout, limit: 32 << 20, cancel: cancel) else {
			return .failure(DockerFailure(Strings.docker.didNotFinish(command: arguments.first ?? "")))
		}
		guard output.status == 0 else {
			let said = String(decoding: output.stderr.isEmpty ? output.stdout : output.stderr, as: UTF8.self)
			return .failure(DockerFailure(String(said.trimmingCharacters(in: .whitespacesAndNewlines).suffix(2000))))
		}
		return .success(output.stdout)
	}

	/// Reports changes of containers until the engine stops answering or `cancel`. Waits all
	/// that time, so it needs a thread of its own.
	public func watchContainers(cancel: CancelToken, onChange: @escaping @Sendable () -> Void) {
		var arguments = ["events", "--format", "{{.Action}}", "--filter", "type=container", "--filter", "type=image"]
		// Without the events of health checks and `exec`, which come all the time.
		for event in ["create", "start", "die", "stop", "destroy", "pause", "unpause", "rename", "health_status",
		              "pull", "tag", "untag", "delete"] {
			arguments += ["--filter", "event=" + event]
		}
		_ = ToolProcess.run(path, arguments, environment: environment, timeout: .infinity, limit: 4 << 20,
		                    cancel: cancel, onOutput: { _ in onChange() })
	}

	/// The objects of `--format json`: one per line, or an array (older Compose).
	static func objects(_ data: Data) -> [[String: Any]] {
		if let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] { return array }
		return data.split(separator: UInt8(ascii: "\n")).compactMap {
			try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]
		}
	}
}
