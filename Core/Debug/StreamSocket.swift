import Foundation

/// A connected socket with one reading thread and writers on any thread. Its number is given
/// back only when nobody uses it any more, a late write could otherwise end in another file.
nonisolated final class StreamSocket: @unchecked Sendable {
	private let descriptor: Int32
	private let lock = NSLock() // released
	private let writeLock = NSLock() // separate, so a blocked write never stalls `shut`
	private var released = false

	/// Takes the socket over.
	init(_ descriptor: Int32) {
		self.descriptor = descriptor
		// A write to a peer that died must fail, not kill the app with SIGPIPE.
		var on: Int32 = 1
		setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
	}

	/// Ends the connection. The reading thread then leaves `read`.
	func shut() {
		lock.withLock {
			if !released { _ = shutdown(descriptor, SHUT_RDWR) }
		}
	}

	/// Passes on what arrives until the connection ends or `receive` returns false, then
	/// closes the socket. Call once, on a thread of its own.
	func read(_ receive: (Data) -> Bool) {
		var chunk = [UInt8](repeating: 0, count: 64 << 10)
		while true {
			let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
			if count < 0, errno == EINTR { continue }
			guard count > 0, receive(Data(chunk[0..<count])) else { break }
		}
		// A blocked write returns once the socket is shut down, then its number can be reused.
		shut()
		writeLock.withLock {
			lock.withLock {
				released = true
				_ = Darwin.close(descriptor)
			}
		}
	}

	/// False when the connection is gone.
	func write(_ data: Data) -> Bool {
		writeLock.lock()
		defer { writeLock.unlock() }
		guard !lock.withLock({ released }) else { return false }
		return data.withUnsafeBytes { bytes in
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
}
