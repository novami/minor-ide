import Foundation
import Network
import os

/// The connection with its messages. Used by one task at a time.
nonisolated final class PostgresTransport: Sendable {
	/// A message, a row for instance, may not be longer.
	static let messageLimit = 128 << 20
	/// Before the sign-in is over.
	static let signInLimit = 1 << 16

	private let socket: ServerSocket
	let isEncrypted: Bool

	private init(socket: ServerSocket, encrypted: Bool) {
		self.socket = socket
		isEncrypted = encrypted
	}

	func cancel() { socket.cancel() }

	func withDeadline<T>(_ work: () async throws -> T) async throws -> T { try await socket.withDeadline(work) }

	/// Says goodbye and closes; only between queries.
	func quit() { socket.close(sending: PostgresProtocol.message("X")) }

	/// Connects, over TLS unless the server is on this Mac and offers none.
	static func connect(_ options: ServerOptions) async throws -> PostgresTransport {
		let context = PostgresStartTLSContext()
		let tls = try ServerTLS(options)
		do {
			let socket = try await ServerSocket.connect(options, tls.parameters(startTLS: PostgresStartTLS.options(context)))
			return PostgresTransport(socket: socket, encrypted: true)
		} catch {
			try Task.checkCancellation()
			if let reason = tls.rejection { throw DatabaseError(Strings.database.certificateRejected(reason: reason)) }
			guard context.refused.withLock({ $0 }) else { throw error }
			guard options.isLoopback, !tls.pinned else { throw DatabaseError(Strings.database.serverWithoutTLS) }
		}
		return PostgresTransport(socket: try await ServerSocket.connect(options, .tcp), encrypted: false)
	}

	func write(_ bytes: [UInt8]) async throws { try await socket.send(bytes) }

	func read(limit: Int = PostgresTransport.messageLimit) async throws -> (type: Character, payload: [UInt8]) {
		var header = PostgresProtocol.Reader(Array(try await socket.read(5)))
		let type = Character(UnicodeScalar(try header.take(1).first ?? 0))
		let length = try header.int32()
		guard length >= 4, length - 4 <= limit else { throw ProtocolViolation() }
		return (type, Array(try await socket.read(length - 4)))
	}

	/// Waits until the server closes the connection.
	func waitForClose() async {
		_ = try? await withDeadline { try await socket.read(1) }
	}
}

/// What the framer learns before TLS starts.
nonisolated final class PostgresStartTLSContext: Sendable {
	/// The server offers no TLS.
	let refused = OSAllocatedUnfairLock(initialState: false)
}

/// Placed between TCP and TLS: asks the server for TLS and, when it agrees, steps aside, so
/// the TLS handshake starts on the same connection.
nonisolated final class PostgresStartTLS: NWProtocolFramerImplementation {
	static let label = "PostgreSQL STARTTLS"
	static let definition = NWProtocolFramer.Definition(implementation: PostgresStartTLS.self)
	private static let contextKey = "context"

	static func options(_ context: PostgresStartTLSContext) -> NWProtocolFramer.Options {
		let options = NWProtocolFramer.Options(definition: definition)
		options[contextKey] = context
		return options
	}

	init(framer: NWProtocolFramer.Instance) {}

	func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
		framer.writeOutput(data: Data(PostgresProtocol.sslRequest))
		return .willMarkReady
	}

	func wakeup(framer: NWProtocolFramer.Instance) {}
	func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
	func cleanup(framer: NWProtocolFramer.Instance) {}
	/// Nothing is written above the framer before it passes the output through.
	func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {}

	func handleInput(framer: NWProtocolFramer.Instance) -> Int {
		var answer: UInt8?
		var extra = false
		_ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 2) { buffer, _ in
			guard let buffer, !buffer.isEmpty else { return 0 }
			answer = buffer[0]
			extra = buffer.count > 1
			return 1
		}
		guard let answer else { return 1 }
		// Anything after the answer did not come through TLS.
		guard answer == UInt8(ascii: "S"), !extra else {
			if answer != UInt8(ascii: "S") {
				(framer.options[Self.contextKey] as? PostgresStartTLSContext)?.refused.withLock { $0 = true }
			}
			framer.markFailed(error: .posix(.EPROTO))
			return 0
		}
		framer.passThroughInput()
		framer.passThroughOutput()
		framer.markReady()
		return 0
	}
}
