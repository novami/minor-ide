import Foundation
import Network
import os
import Security

/// How to reach a database server.
nonisolated public struct ServerOptions: Sendable {
	public var host: String
	public var port: Int
	public var user: String
	public var password: String
	public var database: String
	/// A file with the certificate authorities to trust instead of those of the system.
	public var caFile: String?
	/// A Unix socket leading to the server (an SSH tunnel), used instead of connecting to the
	/// host, which still names the server for TLS.
	public var socket: String?

	public init(host: String, port: Int, user: String, password: String = "", database: String = "",
	            caFile: String? = nil, socket: String? = nil) {
		self.host = host
		self.port = port
		self.user = user
		self.password = password
		self.database = database
		self.caFile = caFile
		self.socket = socket
	}

	/// A server on this Mac, or on the SSH server of a tunnel: TLS is used when offered, and verified only against a chosen
	/// authority file.
	public var isLoopback: Bool { ["localhost", "127.0.0.1", "::1"].contains(host.lowercased()) }
}

/// A broken or unexpected message of a server.
nonisolated struct ProtocolViolation: Error {}

/// The TLS of a connection to a database server.
nonisolated struct ServerTLS {
	let options = NWProtocolTLS.Options()
	/// Why the certificate was refused.
	private let failure = OSAllocatedUnfairLock<String?>(initialState: nil)
	/// A chosen authority file is in use, so an unencrypted connection is never an answer.
	let pinned: Bool

	var rejection: String? { failure.withLock { $0 } }

	init(_ server: ServerOptions) throws {
		let anchors = try server.caFile.map(Self.certificates)
		pinned = anchors != nil
		let verify = !server.isLoopback || anchors != nil
		let host = server.host
		let failure = failure
		sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv12)
		sec_protocol_options_set_tls_server_name(options.securityProtocolOptions, host)
		sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, trust, complete in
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
	}

	/// TLS over TCP, with `startTLS` below it so that it talks to the server first.
	func parameters(startTLS: NWProtocolFramer.Options) -> NWParameters {
		let parameters = NWParameters(tls: options)
		parameters.defaultProtocolStack.applicationProtocols.append(startTLS)
		return parameters
	}

	/// The certificates of a PEM or DER file.
	private static func certificates(_ path: String) throws -> Anchors {
		let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
		guard let data = BoundedRead.data(url, limit: 8 << 20) else { throw DatabaseError(Strings.database.badCAFile(name: url.lastPathComponent)) }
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
}

/// A TCP connection to a database server, read by one task at a time.
nonisolated final class ServerSocket: @unchecked Sendable {
	private static let timeout = DispatchTimeInterval.seconds(15)

	private let connection: NWConnection
	private var buffer: [UInt8] = []
	private var start = 0

	private init(connection: NWConnection) { self.connection = connection }

	deinit { connection.cancel() }

	func cancel() { connection.cancel() }

	/// Connects, including the protocols of `parameters`.
	static func connect(_ options: ServerOptions, _ parameters: NWParameters) async throws -> ServerSocket {
		guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: options.port)) else {
			throw DatabaseError(Strings.database.connectionFailed(reason: String(options.port)))
		}
		let endpoint = options.socket.map { NWEndpoint.unix(path: $0) }
			?? .hostPort(host: NWEndpoint.Host(options.host), port: port)
		let connection = NWConnection(to: endpoint, using: parameters)
		let queue = DispatchQueue(label: "cz.novami.minor.ide.database", qos: .userInitiated)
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
						if case .posix(.ECONNREFUSED) = error, options.socket == nil {
							// Refused is waiting for the server to come up, not worth retrying here.
							finish(.failure(DatabaseError(Strings.database.connectionRefused(host: options.host, port: options.port))))
						} else {
							finish(.failure(DatabaseError(Strings.database.connectionFailed(reason: error.localizedDescription))))
						}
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
		return ServerSocket(connection: connection)
	}

	/// Runs a step of the sign-in, a server that stops answering loses the connection.
	func withDeadline<T>(_ work: () async throws -> T) async throws -> T {
		let timer = DispatchWorkItem { [connection] in connection.cancel() }
		DispatchQueue.global().asyncAfter(deadline: .now() + Self.timeout, execute: timer)
		defer { timer.cancel() }
		return try await withTaskCancellationHandler {
			try await work()
		} onCancel: {
			connection.cancel()
		}
	}

	func send(_ bytes: [UInt8]) async throws {
		try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
			connection.send(content: Data(bytes), completion: .contentProcessed { error in
				if let error { continuation.resume(throwing: error) } else { continuation.resume() }
			})
		}
	}

	/// Sends a goodbye and closes.
	func close(sending bytes: [UInt8]) {
		connection.send(content: Data(bytes), completion: .contentProcessed { [connection] _ in connection.cancel() })
	}

	/// The next `count` bytes.
	func read(_ count: Int) async throws -> ArraySlice<UInt8> {
		while buffer.count - start < count { try await receive() }
		defer { start += count }
		return buffer[start..<start + count]
	}

	/// The next line without its CR LF, of at most `limit` bytes.
	func readLine(limit: Int) async throws -> ArraySlice<UInt8> {
		var searched = 0
		while true {
			if let end = buffer[(start + searched)...].firstIndex(of: 0x0A) {
				defer { start = end + 1 }
				return buffer[start..<(end > start && buffer[end - 1] == 0x0D ? end - 1 : end)]
			}
			searched = buffer.count - start
			guard searched <= limit else { throw ProtocolViolation() }
			try await receive()
		}
	}

	/// Adds what came next to the buffer.
	private func receive() async throws {
		if start > 0 {
			buffer.removeFirst(start)
			start = 0
		}
		buffer += try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
			connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { data, _, _, error in
				if let data, !data.isEmpty {
					continuation.resume(returning: data)
				} else {
					continuation.resume(throwing: error ?? NWError.posix(.ECONNRESET))
				}
			}
		}
	}
}
