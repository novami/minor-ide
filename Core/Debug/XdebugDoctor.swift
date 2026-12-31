import Foundation

/// Checks how Xdebug is set up for a project's PHP (this Mac or a Compose service) and why a debug run
/// could stay silent. It runs `php` a few times, so callers start it for a trusted project only.
nonisolated public enum XdebugDoctor {
	public struct Check: Equatable, Sendable {
		public enum Level: Sendable { case ok, warning, failure }
		public let level: Level
		public let title: String
		public let detail: String
	}

	/// Where PHP runs.
	public struct Target: Sendable {
		public let php: String
		public let container: PHPContainer?
		public let directory: URL
		public let environment: [String: String]

		public init(php: String, container: PHPContainer?, directory: URL, environment: [String: String]) {
			(self.php, self.container, self.directory, self.environment) = (php, container, directory, environment)
		}

		/// The address PHP reaches the IDE at.
		public var clientHost: String { container == nil ? "127.0.0.1" : "host.docker.internal" }

		var location: String {
			container.map { Strings.xdebug.inService(service: $0.service) } ?? Strings.xdebug.onThisMac
		}

		/// Runs PHP code. Nil when it did not start or did not finish.
		func run(_ code: String, timeout: TimeInterval = 15) -> ToolProcess.Output? {
			if let container {
				return ToolProcess.run(container.docker, container.arguments("php", ["-r", code], terminal: false),
				                       environment: environment, directory: directory, timeout: timeout, limit: 1 << 20)
			}
			return ToolProcess.run(php, ["-r", code], environment: environment, directory: directory, timeout: timeout, limit: 1 << 20)
		}
	}

	/// What the extension and PHP report about themselves.
	struct Facts: Decodable, Equatable {
		var version: String
		var loaded: Bool
		var xdebug: String?
		var mode: String?
		var ini: String?
	}

	static let inspection = """
	echo json_encode(["version"=>PHP_VERSION,"loaded"=>extension_loaded("xdebug"),"xdebug"=>phpversion("xdebug")?:null,\
	"mode"=>ini_get("xdebug.mode")?:null,"ini"=>php_ini_loaded_file()?:null]);
	"""

	public static func checks(for target: Target, port: Int, listeningHere: Bool) -> [Check] {
		// PHP may print warnings (a broken extension) before the JSON.
		let text = target.run(inspection).flatMap { $0.status == 0 ? String(decoding: $0.stdout, as: UTF8.self) : nil }
		guard let text, let start = text.firstIndex(of: "{"),
		      let facts = try? JSONDecoder().decode(Facts.self, from: Data(text[start...].utf8)) else {
			let reason = target.container == nil ? Strings.xdebug.phpMissing : Strings.xdebug.phpNotRunning
			return [Check(level: .failure, title: "PHP", detail: reason)]
		}
		return checks(facts: facts, location: target.location, port: port, listeningHere: listeningHere)
	}

	static func checks(facts: Facts, location: String, port: Int, listeningHere: Bool) -> [Check] {
		var list = [Check(level: .ok, title: "PHP", detail: Strings.xdebug.phpOk(version: facts.version, location: location))]
		if !facts.loaded {
			let file = facts.ini ?? "php.ini"
			list.append(Check(level: .failure, title: "Xdebug", detail: Strings.xdebug.extensionMissing(ini: file, version: facts.version)))
		} else if let version = facts.xdebug, !version.hasPrefix("3.") {
			list.append(Check(level: .failure, title: "Xdebug", detail: Strings.xdebug.extensionOld(version: version)))
		} else {
			list.append(Check(level: .ok, title: "Xdebug", detail: Strings.xdebug.extensionOk(version: facts.xdebug ?? "")))
			let mode = facts.mode ?? ""
			list.append(mode.split(separator: ",").contains("debug")
				? Check(level: .ok, title: "xdebug.mode", detail: Strings.xdebug.modeOk)
				: Check(level: .warning, title: "xdebug.mode", detail: Strings.xdebug.modeNo(mode: mode.isEmpty ? "off" : mode)))
		}
		list.append(portCheck(port, listeningHere: listeningHere))
		return list
	}

	static func portCheck(_ port: Int, listeningHere: Bool) -> Check {
		let title = Strings.xdebug.portTitle(port: port)
		if listeningHere { return Check(level: .ok, title: title, detail: Strings.xdebug.portOurs) }
		guard let (descriptor, _) = XdebugSession.listen(port: UInt16(port)) else {
			return Check(level: .warning, title: title, detail: Strings.xdebug.portBusy)
		}
		Darwin.close(descriptor)
		return Check(level: .ok, title: title, detail: Strings.xdebug.portFree)
	}

	/// Whether PHP gets through to a listener of this Mac. When MinorIDE listens on `port` already that
	/// listener is the one reached, otherwise a short-lived one takes its place.
	public static func verifyConnection(for target: Target, port: Int, listeningHere: Bool) -> Check {
		let title = Strings.xdebug.connectionTitle
		var temporary: Int32 = -1
		if !listeningHere {
			guard let (descriptor, _) = XdebugSession.listen(port: UInt16(port)) else {
				return Check(level: .warning, title: title, detail: Strings.xdebug.portBusy)
			}
			temporary = descriptor
		}
		defer { if temporary >= 0 { Darwin.close(temporary) } }
		let host = target.clientHost
		// A connection is complete once the system queued it: nothing has to accept it.
		let code = "$s=@fsockopen(\"\(host)\",\(port),$e,$m,5);echo $s?\"ok\":\"fail\";"
		guard let output = target.run(code, timeout: 20) else {
			return Check(level: .failure, title: title, detail: Strings.xdebug.phpNotRunning)
		}
		let reached = String(decoding: output.stdout, as: UTF8.self).hasSuffix("ok")
		return reached ? Check(level: .ok, title: title, detail: Strings.xdebug.connectionOk(host: host, port: port))
			: Check(level: .failure, title: title, detail: Strings.xdebug.connectionFailed(host: host, port: port))
	}

	/// The settings that make PHP of that place connect to MinorIDE without help from the IDE.
	public static func settings(for target: Target?, port: Int) -> String {
		let host = target?.clientHost ?? "127.0.0.1"
		return """
		zend_extension=xdebug
		xdebug.mode=debug
		xdebug.start_with_request=trigger
		xdebug.client_host=\(host)
		xdebug.client_port=\(port)
		"""
	}
}
