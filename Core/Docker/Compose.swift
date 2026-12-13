import Foundation

/// The Compose application of a project: what its files declare and what runs.
nonisolated public enum Compose {
	/// What a service asks for that reaches out of its container.
	public enum Risk: Equatable, Sendable {
		case privileged
		/// A namespace setting such as `network_mode` or `pid` set to `host`.
		case host(String)
		case capability(String)
		case device(String)
		case unconfined(String)
		/// A path of this Mac outside the project.
		case mount(String)
		/// A program of this Mac that Compose runs in place of a container (`provider`).
		case provider(String)
		/// A folder of this Mac outside the project that a build reads.
		case build(String)
		/// A build that may use the SSH keys of this Mac.
		case sshAgent
	}

	/// A folder of this Mac mounted into a service.
	public struct Mount: Equatable, Sendable {
		public let source: String
		public let target: String
	}

	public struct Service: Equatable, Sendable {
		public let name: String
		public var mounts: [Mount] = []
		public var risks: [Risk] = []
		/// `running`, `exited`…, nil without a container.
		public var state: String?
		/// What Docker says about it, such as the uptime or the exit code.
		public var status = ""
		/// Published ports as `8080→80`.
		public var ports: [String] = []

		public var isRunning: Bool { state == "running" }
	}

	/// The files `docker compose` looks for in the folder it runs in.
	static let files = ["compose.yaml", "compose.yml", "docker-compose.yaml", "docker-compose.yml"]

	public static func isConfigured(_ root: URL) -> Bool {
		files.contains { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }
	}

	/// The declared services, by name, from `docker compose config --format json`.
	static func services(config data: Data, root: URL) -> [Service]? {
		guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
		      let services = object["services"] as? [String: Any] else { return nil }
		// A named volume may be a folder of this Mac in disguise.
		var devices: [String: String] = [:]
		for (name, value) in object["volumes"] as? [String: Any] ?? [:] {
			let options = (value as? [String: Any])?["driver_opts"] as? [String: Any]
			if let device = options?["device"] as? String, device.hasPrefix("/") { devices[name] = device }
		}
		// Secrets and configs read from files are mounted into the services using them.
		func files(_ section: String) -> [String: String] {
			(object[section] as? [String: Any] ?? [:]).compactMapValues { ($0 as? [String: Any])?["file"] as? String }
		}
		let shared = ["secrets": files("secrets"), "configs": files("configs")]
		return services.sorted { $0.key < $1.key }.map { name, value in
			let declared = value as? [String: Any] ?? [:]
			var service = Service(name: name)
			// Lifecycle hooks can be privileged in a service that is not.
			let hooks = ["post_start", "pre_stop"].flatMap { declared[$0] as? [[String: Any]] ?? [] }
			let build = declared["build"] as? [String: Any]
			if ([declared, build ?? [:]] + hooks).contains(where: { $0["privileged"] as? Bool == true }) {
				service.risks.append(.privileged)
			}
			for key in ["network_mode", "pid", "ipc", "uts", "cgroup", "userns_mode"] where declared[key] as? String == "host" {
				service.risks.append(.host(key))
			}
			if build?["network"] as? String == "host" { service.risks.append(.host("build.network")) }
			service.risks += (build?["entitlements"] as? [String] ?? []).map(Risk.unconfined)
			service.risks += (declared["device_cgroup_rules"] as? [String] ?? []).map(Risk.device)
			// Volumes of a container outside this application. Those of its services are checked above.
			service.risks += (declared["volumes_from"] as? [String] ?? []).filter { $0.hasPrefix("container:") }.map(Risk.mount)
			service.risks += (declared["cap_add"] as? [String] ?? []).map(Risk.capability)
			for device in declared["devices"] as? [Any] ?? [] {
				let source = (device as? [String: Any])?["source"] as? String ?? device as? String
				if let source { service.risks.append(.device(source)) }
			}
			service.risks += (declared["security_opt"] as? [String] ?? [])
				.filter { $0.hasSuffix("unconfined") || $0.hasSuffix("disable") }.map(Risk.unconfined)
			for volume in declared["volumes"] as? [[String: Any]] ?? [] {
				guard let source = volume["source"] as? String, let target = volume["target"] as? String else { continue }
				let path = volume["type"] as? String == "bind" ? source : devices[source]
				guard let path else { continue }
				if volume["type"] as? String == "bind" { service.mounts.append(Mount(source: path, target: target)) }
				if !isInside(path, root) { service.risks.append(.mount(path)) }
			}
			if let type = (declared["provider"] as? [String: Any])?["type"] as? String { service.risks.append(.provider(type)) }
			if let build {
				let extra = (build["additional_contexts"] as? [String: Any] ?? [:]).values.compactMap { $0 as? String }
				for path in ([build["context"] as? String].compactMap { $0 } + extra.sorted())
				where path.hasPrefix("/") && !isInside(path, root) {
					service.risks.append(.build(path))
				}
				if build["ssh"] != nil { service.risks.append(.sshAgent) }
			}
			for (section, paths) in shared.sorted(by: { $0.key < $1.key }) {
				let uses = (declared[section] as? [[String: Any]] ?? []) + (section == "secrets" ? build?["secrets"] as? [[String: Any]] ?? [] : [])
				for use in uses {
					guard let source = use["source"] as? String, let path = paths[source], !isInside(path, root) else { continue }
					service.risks.append(.mount(path))
				}
			}
			// The engine's own socket: control over everything it runs.
			if declared["use_api_socket"] as? Bool == true { service.risks.append(.mount("/var/run/docker.sock")) }
			return service
		}
	}

	private static func isInside(_ path: String, _ root: URL) -> Bool {
		let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
		let base = root.resolvingSymlinksInPath().path
		return real == base || real.hasPrefix(base + "/")
	}

	/// Puts the state of the containers (`docker compose ps --all --format json`) into the
	/// services. A service with several containers counts as running when one of them runs.
	static func apply(containers data: Data, to services: inout [Service]) {
		for container in DockerTool.objects(data) {
			guard let name = container["Service"] as? String,
			      let index = services.firstIndex(where: { $0.name == name }),
			      let state = container["State"] as? String else { continue }
			if !services[index].isRunning {
				services[index].state = state
				services[index].status = container["Status"] as? String ?? ""
			}
			for publisher in container["Publishers"] as? [[String: Any]] ?? [] {
				guard let published = publisher["PublishedPort"] as? Int, published > 0,
				      let target = publisher["TargetPort"] as? Int else { continue }
				let port = "\(published)→\(target)"
				if !services[index].ports.contains(port) { services[index].ports.append(port) }
			}
		}
	}
}

nonisolated extension DockerTool {
	/// The services declared by the project's Compose files.
	public func composeConfiguration(_ root: URL) -> Result<[Compose.Service], DockerFailure> {
		run(["compose", "config", "--format", "json"], in: root).flatMap { data in
			Compose.services(config: data, root: root).map { .success($0) }
				?? .failure(DockerFailure(Strings.docker.noServices))
		}
	}

	/// The declared services with the state of their containers.
	public func composeServices(_ root: URL) -> Result<[Compose.Service], DockerFailure> {
		composeConfiguration(root).flatMap { declared in
			run(["compose", "ps", "--all", "--format", "json"], in: root).map { data in
				var services = declared
				Compose.apply(containers: data, to: &services)
				return services
			}
		}
	}
}
