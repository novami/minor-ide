import Foundation

/// A container of the engine, also one that no project here knows.
nonisolated public struct DockerContainer: Equatable, Sendable {
	public let id: String
	public let name: String
	public let image: String
	/// `running`, `exited`, `paused`…
	public let state: String
	public let status: String
	public let ports: String

	public var isRunning: Bool { state == "running" }
	/// Paused and restarting containers must be stopped before removal too.
	public var isActive: Bool { ["running", "paused", "restarting"].contains(state) }
}

nonisolated public struct DockerImage: Equatable, Sendable {
	public let id: String
	public let repository: String
	public let tag: String
	public let size: String
	public let age: String

	/// What names the image in a command: its tag, else its ID.
	public var reference: String {
		repository == "<none>" || tag == "<none>" ? id : repository + ":" + tag
	}
}

/// What a running container uses, as Docker words it.
nonisolated public struct DockerUsage: Equatable, Sendable {
	public let processor: String
	public let memory: String
}

nonisolated extension DockerTool {
	public func containers() -> Result<[DockerContainer], DockerFailure> {
		run(["ps", "--all", "--format", "{{json .}}"]).map(Self.containers)
	}

	public func images() -> Result<[DockerImage], DockerFailure> {
		run(["image", "ls", "--format", "{{json .}}"]).map(Self.images)
	}

	/// By container ID, for the running ones. Docker measures for a moment first.
	public func usage() -> Result<[String: DockerUsage], DockerFailure> {
		run(["stats", "--no-stream", "--format", "{{json .}}"]).map(Self.usage)
	}

	/// `start`, `stop` or `restart`.
	public func change(_ action: String, containers: [String]) -> Result<Void, DockerFailure> {
		run([action, "--"] + containers, timeout: 120).map { _ in () }
	}

	/// With `running`, running containers are stopped first. Volumes always stay.
	public func remove(containers: [String], running: Bool) -> Result<Void, DockerFailure> {
		run(["rm"] + (running ? ["--force"] : []) + ["--"] + containers, timeout: 120).map { _ in () }
	}

	/// Never forced: Docker keeps an image that a container needs.
	public func remove(images: [String]) -> Result<Void, DockerFailure> {
		run(["image", "rm", "--"] + images, timeout: 120).map { _ in () }
	}

	/// The names of the containers made from an image or from one built on it.
	public func containers(using image: String) -> [String] {
		let result = run(["ps", "--all", "--filter", "ancestor=" + image, "--format", "{{.Names}}"])
		guard case .success(let data) = result else { return [] }
		return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
	}

	static func containers(_ data: Data) -> [DockerContainer] {
		objects(data).compactMap { object in
			guard let id = object["ID"] as? String, let name = object["Names"] as? String else { return nil }
			return DockerContainer(id: id, name: name, image: object["Image"] as? String ?? "",
			                       state: object["State"] as? String ?? "", status: object["Status"] as? String ?? "",
			                       ports: object["Ports"] as? String ?? "")
		}.sorted { ($0.isRunning ? 0 : 1, $0.name) < ($1.isRunning ? 0 : 1, $1.name) }
	}

	static func images(_ data: Data) -> [DockerImage] {
		objects(data).compactMap { object in
			guard let id = object["ID"] as? String else { return nil }
			return DockerImage(id: id, repository: object["Repository"] as? String ?? "<none>",
			                   tag: object["Tag"] as? String ?? "<none>", size: object["Size"] as? String ?? "",
			                   age: object["CreatedSince"] as? String ?? "")
		}.sorted { ($0.repository, $0.tag, $0.id) < ($1.repository, $1.tag, $1.id) }
	}

	static func usage(_ data: Data) -> [String: DockerUsage] {
		var usage: [String: DockerUsage] = [:]
		for object in objects(data) {
			guard let id = object["ID"] as? String, let processor = object["CPUPerc"] as? String,
			      let memory = object["MemUsage"] as? String else { continue }
			// "1.5MiB / 3.8GiB": the limit of the whole engine says little.
			usage[id] = DockerUsage(processor: processor, memory: memory.components(separatedBy: " / ").first ?? memory)
		}
		return usage
	}
}
