import Foundation
import Network
import os

/// The connection with its packets. Used by one task at a time.
nonisolated final class MySQLTransport: Sendable {
	/// A packet, or a row split over several, may not grow past this.
	private static let packetLimit = 128 << 20

	private let socket: ServerSocket
	/// The sequence number of the next packet.
	private let sequence = OSAllocatedUnfairLock<UInt8>(initialState: 0)
	let isEncrypted: Bool

	private init(socket: ServerSocket, encrypted: Bool) {
		self.socket = socket
		isEncrypted = encrypted
	}

	func cancel() { socket.cancel() }

	func withDeadline<T>(_ work: () async throws -> T) async throws -> T { try await socket.withDeadline(work) }

	/// Says goodbye and closes. Only between commands.
	func quit() { socket.close(sending: MySQLProtocol.packet([1], sequence: 0)) }

	// MARK: Connecting

	/// Connects and returns the greeting of the server, over TLS unless the server is on this
	/// Mac and offers none.
	static func connect(_ options: ServerOptions) async throws -> (MySQLTransport, MySQLProtocol.Greeting) {
		let context = MySQLStartTLSContext(database: !options.database.isEmpty)
		let tls = try ServerTLS(options)
		do {
			let socket = try await ServerSocket.connect(options, tls.parameters(startTLS: MySQLStartTLS.options(context)))
			let transport = MySQLTransport(socket: socket, encrypted: true)
			guard let payload = context.state.withLock({ $0.greeting }) else { throw ProtocolViolation() }
			// The framer has sent the request for TLS as packet 1.
			transport.sequence.withLock { $0 = 2 }
			return (transport, try MySQLProtocol.Greeting(payload))
		} catch {
			try Task.checkCancellation()
			let state = context.state.withLock { $0 }
			if let reason = tls.rejection { throw DatabaseError(Strings.database.certificateRejected(reason: reason)) }
			guard state.refused, let payload = state.greeting else { throw error }
			// Throws the error the server sent instead of a greeting.
			_ = try MySQLProtocol.Greeting(payload)
			guard options.isLoopback, !tls.pinned else { throw DatabaseError(Strings.database.serverWithoutTLS) }
		}
		let transport = MySQLTransport(socket: try await ServerSocket.connect(options, .tcp), encrypted: false)
		do {
			return (transport, try await transport.withDeadline {
				try MySQLProtocol.Greeting(try await transport.read(limit: MySQLProtocol.greetingLimit))
			})
		} catch {
			transport.cancel()
			throw error
		}
	}

	// MARK: Packets

	/// Starts a command: its packets are numbered from zero.
	func send(command: [UInt8]) async throws {
		sequence.withLock { $0 = 0 }
		try await write(command)
	}

	func write(_ payload: [UInt8]) async throws {
		var rest = payload[...]
		var data: [UInt8] = []
		// A payload of the full size, an empty one too, ends the series.
		repeat {
			let part = rest.prefix(MySQLProtocol.maxPacket)
			rest = rest.dropFirst(part.count)
			data += MySQLProtocol.packet(Array(part), sequence: nextSequence())
			if part.count < MySQLProtocol.maxPacket { break }
		} while true
		try await socket.send(data)
	}

	private func nextSequence() -> UInt8 {
		sequence.withLock { sequence in
			defer { sequence &+= 1 }
			return sequence
		}
	}

	func read(limit: Int = MySQLTransport.packetLimit) async throws -> [UInt8] {
		var payload: [UInt8] = []
		while true {
			let header = Array(try await socket.read(4))
			let length = Int(header[0]) | Int(header[1]) << 8 | Int(header[2]) << 16
			guard header[3] == nextSequence(), length <= limit - payload.count else { throw ProtocolViolation() }
			payload += try await socket.read(length)
			if length < MySQLProtocol.maxPacket { return payload }
		}
	}
}
