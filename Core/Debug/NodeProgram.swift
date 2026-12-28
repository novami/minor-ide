import Foundation

/// A program of Node for the debugger, on this Mac or in a container. A helper starts it and passes the messages of the debugger
/// by its input and output (`Resources/NodeDebug`), so no port opens on either side.
nonisolated public struct NodeProgram: Sendable {
	public let executable: String
	public let arguments: [String]
	public let directory: URL
	public let environment: [String: String]
	/// Where the container has the files of this Mac.
	public let mappings: [PathMapping]

	/// Nil without the helper, which is a part of the application. `node` runs it on this Mac.
	public init?(_ command: ProjectRun.Command, node: String, environment: [String: String]) {
		func script(_ name: String, _ type: String) -> String? {
			Bundle.main.url(forResource: name, withExtension: type, subdirectory: "NodeDebug").flatMap { BoundedRead.text($0) }
		}
		guard let host = script("host", "js"), let inside = script("inside", "cjs") else { return nil }
		(directory, self.environment) = (command.directory, environment)
		if let container = command.container {
			executable = container.docker
			// The program is an argument here, whose path has to be that of the container too.
			arguments = container.arguments("node", ["-e", host, "--", inside, command.executable] + command.arguments, terminal: false, variables: command.variables)
			mappings = container.pathMappings
		} else {
			executable = node
			arguments = ["-e", host, "--", inside, command.executable] + command.arguments
			mappings = []
		}
	}
}
