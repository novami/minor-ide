import Foundation

/// A request the debug adapter refused, or the end of the connection to it.
nonisolated public struct DAPError: Error, Equatable, Sendable {
	public let message: String
	public static let closed = DAPError(message: "the debug adapter closed the connection")
}

/// Debug Adapter Protocol client over a connected socket.
nonisolated public final class DAPClient: @unchecked Sendable {
	private let descriptor: Int32
	private let lock = NSLock() // pending requests, closed state
	private let writeLock = NSLock() // separate, so a blocked write never stalls reading
	private var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
	private var sequence = 0
	private var closed = false
	private var released = false
	private let onEvent: @Sendable (String, JSONValue) -> Void
	private let onClose: @Sendable () -> Void

	/// Takes the socket over. `onEvent` gets the events in the order sent and `onClose` is
	/// called once at the end, both on the reading thread.
	public init(descriptor: Int32, onEvent: @escaping @Sendable (String, JSONValue) -> Void,
	            onClose: @escaping @Sendable () -> Void) {
		self.descriptor = descriptor
		self.onEvent = onEvent
		self.onClose = onClose
		// A write to an adapter that died must fail, not kill the app with SIGPIPE.
		var on: Int32 = 1
		setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
		Thread.detachNewThread { self.read() }
	}

	/// Ends the connection. Waiting requests fail.
	public func close() {
		lock.withLock {
			if !released { _ = shutdown(descriptor, SHUT_RDWR) }
		}
	}

	/// The body of the answer. `.null` when it has none.
	@discardableResult
	public func request(_ command: String, _ arguments: JSONValue = [:]) async throws -> JSONValue {
		try await withCheckedThrowingContinuation { continuation in
			let id: Int? = lock.withLock {
				guard !closed else { return nil }
				sequence += 1
				pending[sequence] = continuation
				return sequence
			}
			guard let id else { return continuation.resume(throwing: DAPError.closed) }
			let message: JSONValue = ["seq": .number(Double(id)), "type": "request", "command": .string(command),
			                          "arguments": arguments]
			if (try? write(message)) != true {
				lock.withLock { pending.removeValue(forKey: id) }?.resume(throwing: DAPError.closed)
			}
		}
	}

	private func write(_ message: JSONValue) throws -> Bool {
		let frame = MessageFrames.frame(try JSONEncoder().encode(message))
		writeLock.lock()
		defer { writeLock.unlock() }
		guard !lock.withLock({ released }) else { return false }
		return frame.withUnsafeBytes { bytes in
			var sent = 0
			while sent < bytes.count {
				let count = Darwin.write(descriptor, bytes.baseAddress?.advanced(by: sent), bytes.count - sent)
				if count < 0, errno == EINTR { continue }
				guard count > 0 else { return false }
				sent += count
			}
			return true
		}
	}

	private func read() {
		var frames = MessageFrames()
		var chunk = [UInt8](repeating: 0, count: 64 << 10)
		while !frames.broken {
			let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
			if count < 0, errno == EINTR { continue }
			guard count > 0 else { break }
			for body in frames.append(Data(chunk[0..<count])) { dispatch(body) }
		}
		let waiting = lock.withLock {
			closed = true
			defer { pending = [:] }
			return Array(pending.values)
		}
		// A blocked write returns once the socket is shut down, then its number can be reused.
		_ = shutdown(descriptor, SHUT_RDWR)
		writeLock.withLock {
			lock.withLock {
				released = true
				_ = Darwin.close(descriptor)
			}
		}
		for continuation in waiting { continuation.resume(throwing: DAPError.closed) }
		onClose()
	}

	private func dispatch(_ body: Data) {
		guard let message = try? JSONDecoder().decode(JSONValue.self, from: body) else { return }
		let content = message["body"] ?? .null
		switch message["type"]?.stringValue {
		case "event":
			if let event = message["event"]?.stringValue { onEvent(event, content) }
		case "response":
			guard let id = message["request_seq"]?.intValue,
			      let continuation = lock.withLock({ pending.removeValue(forKey: id) }) else { return }
			if message["success"] == true {
				continuation.resume(returning: content)
			} else {
				let text = content["error"]?["format"]?.stringValue ?? message["message"]?.stringValue ?? ""
				continuation.resume(throwing: DAPError(message: text))
			}
		default:
			break // The adapter asks nothing that this client offers.
		}
	}
}
