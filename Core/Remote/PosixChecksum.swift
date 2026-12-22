import Foundation

/// The checksum of the POSIX `cksum` command, which every server has. It tells an accidental
/// change of a file, not a forged one.
nonisolated enum PosixChecksum {
	private static let table: [UInt32] = (0..<256).map { index in
		(0..<8).reduce(UInt32(index) << 24) { crc, _ in crc & 0x8000_0000 != 0 ? crc << 1 ^ 0x04C1_1DB7 : crc << 1 }
	}

	/// The sum and the length as `cksum` prints them.
	static func sum(_ data: Data) -> String {
		let table = table
		func step(_ crc: UInt32, _ byte: UInt8) -> UInt32 { crc << 8 ^ table[Int(UInt8(crc >> 24) ^ byte)] }
		var crc = data.withUnsafeBytes { $0.reduce(0, step) }
		var length = data.count
		while length > 0 {
			crc = step(crc, UInt8(length & 0xFF))
			length >>= 8
		}
		return "\(~crc) \(data.count)"
	}
}
