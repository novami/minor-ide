import Foundation
import Network
import os

/// What the framer reads in plain text before TLS starts. The framer fills it on the queue of
/// the connection; `greeting` is read after the connection is ready or has failed.
nonisolated final class MySQLStartTLSContext: Sendable {
	struct State {
		/// Payload of the first packet of the server.
		var greeting: [UInt8]?
		/// The server offers no TLS, or sent an error instead of a greeting.
		var refused = false
	}

	let state = OSAllocatedUnfairLock(initialState: State())
	let database: Bool

	init(database: Bool) { self.database = database }
}

/// Placed between TCP and TLS: reads the greeting, asks the server for TLS and then steps
/// aside, so the TLS handshake starts on the same connection.
nonisolated final class MySQLStartTLS: NWProtocolFramerImplementation {
	static let label = "MySQL STARTTLS"
	static let definition = NWProtocolFramer.Definition(implementation: MySQLStartTLS.self)
	private static let contextKey = "context"

	static func options(_ context: MySQLStartTLSContext) -> NWProtocolFramer.Options {
		let options = NWProtocolFramer.Options(definition: definition)
		options[contextKey] = context
		return options
	}

	init(framer: NWProtocolFramer.Instance) {}

	func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult { .willMarkReady }
	func wakeup(framer: NWProtocolFramer.Instance) {}
	func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
	func cleanup(framer: NWProtocolFramer.Instance) {}
	/// Nothing is written above the framer before it passes the output through.
	func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {}

	func handleInput(framer: NWProtocolFramer.Instance) -> Int {
		var length = 0
		let hasHeader = framer.parseInput(minimumIncompleteLength: 4, maximumLength: 4) { buffer, _ in
			guard let buffer, buffer.count >= 4 else { return 0 }
			length = Int(buffer[0]) | Int(buffer[1]) << 8 | Int(buffer[2]) << 16
			return 0
		}
		guard hasHeader else { return 4 }
		guard let context = framer.options[Self.contextKey] as? MySQLStartTLSContext,
		      length > 0, length <= MySQLProtocol.greetingLimit else {
			framer.markFailed(error: .posix(.EPROTO))
			return 0
		}
		var greeting: [UInt8]?
		let total = 4 + length
		_ = framer.parseInput(minimumIncompleteLength: total, maximumLength: total) { buffer, _ in
			guard let buffer, buffer.count >= total else { return 0 }
			greeting = Array(buffer[4..<total])
			return total
		}
		guard let greeting else { return total }
		guard let parsed = try? MySQLProtocol.Greeting(greeting), parsed.capabilities & MySQLProtocol.Capability.ssl != 0 else {
			context.state.withLock { $0 = .init(greeting: greeting, refused: true) }
			framer.markFailed(error: .posix(.EPROTO))
			return 0
		}
		context.state.withLock { $0.greeting = greeting }
		let request = MySQLProtocol.sslRequest(capabilities: parsed.clientCapabilities(database: context.database, tls: true))
		framer.writeOutput(data: Data(MySQLProtocol.packet(request, sequence: 1)))
		framer.passThroughInput()
		framer.passThroughOutput()
		framer.markReady()
		return 0
	}
}
