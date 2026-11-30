import Foundation
import Network
import os
import Security

/// How to reach a MySQL or MariaDB server.
nonisolated public struct MySQLOptions: Sendable {
	public var host: String
	public var port: Int
	public var user: String
	public var password: String
	public var database: String
	/// A file with the certificate authorities to trust instead of those of the system.
	public var caFile: String?

	public init(host: String, port: Int = 3306, user: String, password: String = "", database: String = "",
	            caFile: String? = nil) {
		self.host = host
		self.port = port
		self.user = user
		self.password = password
		self.database = database
		self.caFile = caFile
	}

	/// A server on this Mac: TLS is used when offered, and verified only against a chosen
	/// authority file.
	public var isLoopback: Bool { ["localhost", "127.0.0.1", "::1"].contains(host.lowercased()) }
}

/// The TCP connection with its packets. Used by one task at a time.
nonisolated final class MySQLTransport: @unchecked Sendable {
	/// A packet, or a row split over several, may not grow past this.
	private static let packetLimit = 128 << 20
	private static let timeout = DispatchTimeInterval.seconds(15)

	private let connection: NWConnection
	private var buffer: [UInt8] = []
	private var start = 0
	/// The sequence number of the next packet.
	private(set) var sequence: UInt8 = 0
	let isEncrypted: Bool

	private init(connection: NWConnection, encrypted: Bool) {
		self.connection = connection
		isEncrypted = encrypted
	}

	deinit { connection.cancel() }

	func cancel() { connection.cancel() }

	/// Says goodbye and closes; only between commands.
	func quit() {
		connection.send(content: Data(MySQLProtocol.packet([1], sequence: 0)), completion: .contentProcessed { [connection] _ in
			connection.cancel()
		})
	}

	// MARK: Connecting

	/// Connects and returns the greeting of the server, over TLS unless the server is on this
	/// Mac and offers none.
	static func connect(_ options: MySQLOptions) async throws -> (MySQLTransport, MySQLProtocol.Greeting) {
		let context = MySQLStartTLSContext(database: !options.database.isEmpty)
		let anchors = try options.caFile.map(certificates)
		let failure = OSAllocatedUnfairLock<String?>(initialState: nil)

		let tls = NWProtocolTLS.Options()
		let verify = !options.isLoopback || anchors != nil
		let host = options.host
		sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
		sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, host)
		sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
			guard verify else { return complete(true) }
			let trust = sec_trust_copy_ref(trust).takeRetainedValue()
			SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString))
			if let anchors {
				SecTrustSetAnchorCertificates(trust, anchors.list as CFArray)
				SecTrustSetAnchorCertificatesOnly(trust, true)
			}
			var error: CFError?
			let trusted = SecTrustEvaluateWithError(trust, &error)
			if !trusted {
				let reason = error.map { CFErrorCopyDescription($0) as String } ?? ""
				failure.withLock { $0 = reason }
			}
			complete(trusted)
		}, DispatchQueue.global(qos: .userInitiated))

		let parameters = NWParameters(tls: tls)
		// Below TLS, so it talks to the server first.
		parameters.defaultProtocolStack.applicationProtocols.append(MySQLStartTLS.options(context))
		do {
			let transport = try await ready(options, parameters, encrypted: true)
			guard let payload = context.state.withLock({ $0.greeting }) else { throw MySQLProtocol.Malformed() }
			// The framer has sent the request for TLS as packet 1.
			transport.sequence = 2
			return (transport, try MySQLProtocol.Greeting(payload))
		} catch {
			try Task.checkCancellation()
			let state = context.state.withLock { $0 }
			if let reason = failure.withLock({ $0 }) {
				throw DatabaseError(Strings.database.certificateRejected(reason: reason))
			}
			guard state.refused, let payload = state.greeting else { throw error }
			// Throws the error the server sent instead of a greeting.
			_ = try MySQLProtocol.Greeting(payload)
			guard options.isLoopback, anchors == nil else { throw DatabaseError(Strings.database.serverWithoutTLS) }
		}
		let transport = try await ready(options, .tcp, encrypted: false)
		do {
			return (transport, try await withTaskCancellationHandler {
				// A server that accepts the connection and stays silent.
				let guardTimer = DispatchWorkItem { transport.cancel() }
				DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: guardTimer)
				defer { guardTimer.cancel() }
				return try MySQLProtocol.Greeting(try await transport.read(limit: MySQLProtocol.greetingLimit))
			} onCancel: {
				transport.cancel()
			})
		} catch {
			transport.cancel()
			throw error
		}
	}

	private static func ready(_ options: MySQLOptions, _ parameters: NWParameters,
	                          encrypted: Bool) async throws -> MySQLTransport {
		guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: options.port)) else {
			throw DatabaseError(Strings.database.connectionFailed(reason: String(options.port)))
		}
		let connection = NWConnection(host: NWEndpoint.Host(options.host), port: port, using: parameters)
		let queue = DispatchQueue(label: "cz.novami.minor.ide.mysql", qos: .userInitiated)
		let resumed = OSAllocatedUnfairLock(initialState: false)
		try await withTaskCancellationHandler {
			try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
				@Sendable func finish(_ result: Result<Void, Error>) {
					let first = resumed.withLock { done in
						defer { done = true }
						return !done
					}
					guard first else { return }
					if case .failure = result { connection.cancel() }
					continuation.resume(with: result)
				}
				connection.stateUpdateHandler = { state in
					switch state {
					case .ready: finish(.success(()))
					case .waiting(let error), .failed(let error):
						finish(.failure(DatabaseError(Strings.database.connectionFailed(reason: error.localizedDescription))))
					case .cancelled: finish(.failure(CancellationError()))
					default: break
					}
				}
				connection.start(queue: queue)
				queue.asyncAfter(deadline: .now() + timeout) {
					finish(.failure(DatabaseError(Strings.database.connectionTimedOut)))
				}
			}
		} onCancel: {
			connection.cancel()
		}
		return MySQLTransport(connection: connection, encrypted: encrypted)
	}

	/// The certificates of a PEM or DER file.
	private static func certificates(_ path: String) throws -> Anchors {
		let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
		let data = try Data(contentsOf: url)
		let text = String(decoding: data, as: UTF8.self)
		var blocks = text.components(separatedBy: "-----BEGIN CERTIFICATE-----").dropFirst().compactMap {
			$0.components(separatedBy: "-----END CERTIFICATE-----").first
				.flatMap { Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }
		}
		if blocks.isEmpty { blocks = [data] }
		let list = blocks.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
		guard !list.isEmpty else { throw DatabaseError(Strings.database.badCAFile(name: url.lastPathComponent)) }
		return Anchors(list: list)
	}

	/// Certificates are immutable.
	private struct Anchors: @unchecked Sendable {
		let list: [SecCertificate]
	}

	// MARK: Packets

	/// Starts a command: its packets are numbered from zero.
	func send(command: [UInt8]) async throws {
		sequence = 0
		try await write(command)
	}

	func write(_ payload: [UInt8]) async throws {
		var rest = payload[...]
		var data: [UInt8] = []
		// A payload of the full size, an empty one too, ends the series.
		repeat {
			let part = rest.prefix(MySQLProtocol.maxPacket)
			rest = rest.dropFirst(part.count)
			data += MySQLProtocol.packet(Array(part), sequence: sequence)
			sequence &+= 1
			if part.count < MySQLProtocol.maxPacket { break }
		} while true
		try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
			connection.send(content: Data(data), completion: .contentProcessed { error in
				if let error { continuation.resume(throwing: error) } else { continuation.resume() }
			})
		}
	}

	func read(limit: Int = MySQLTransport.packetLimit) async throws -> [UInt8] {
		var payload: [UInt8] = []
		while true {
			try await fill(4)
			let length = Int(buffer[start]) | Int(buffer[start + 1]) << 8 | Int(buffer[start + 2]) << 16
			guard buffer[start + 3] == sequence, length <= limit - payload.count else { throw MySQLProtocol.Malformed() }
			sequence &+= 1
			try await fill(4 + length)
			payload += buffer[(start + 4)..<(start + 4 + length)]
			start += 4 + length
			if length < MySQLProtocol.maxPacket { return payload }
		}
	}

	/// Receives until `count` unread bytes are buffered.
	private func fill(_ count: Int) async throws {
		while buffer.count - start < count {
			if start > 0 {
				buffer.removeFirst(start)
				start = 0
			}
			let data = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
				connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { data, _, _, error in
					if let data, !data.isEmpty {
						continuation.resume(returning: data)
					} else {
						continuation.resume(throwing: error ?? NWError.posix(.ECONNRESET))
					}
				}
			}
			buffer += data
		}
	}
}
