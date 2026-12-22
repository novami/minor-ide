/// Reads the fields of a server's message in order. The protocols add their own numbers.
/// Reading past the end throws, a hostile length included.
nonisolated struct ByteReader {
	let bytes: [UInt8]
	private(set) var offset = 0

	init(_ bytes: [UInt8]) { self.bytes = bytes }

	var remaining: Int { bytes.count - offset }

	mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
		guard count >= 0, count <= remaining else { throw ProtocolViolation() }
		defer { offset += count }
		return bytes[offset..<offset + count]
	}

	mutating func nullTerminated() throws -> ArraySlice<UInt8> {
		guard let end = bytes[offset...].firstIndex(of: 0) else { throw ProtocolViolation() }
		defer { offset = end + 1 }
		return bytes[offset..<end]
	}

	mutating func rest() -> ArraySlice<UInt8> {
		defer { offset = bytes.count }
		return bytes[offset...]
	}
}
