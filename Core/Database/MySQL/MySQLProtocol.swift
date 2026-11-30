import CryptoKit
import Foundation

/// The parts of the MySQL client protocol (version 4.1 and later) the client needs.
nonisolated enum MySQLProtocol {
	enum Capability {
		static let longPassword: UInt32 = 1
		static let longFlag: UInt32 = 1 << 2
		static let connectWithDatabase: UInt32 = 1 << 3
		static let protocol41: UInt32 = 1 << 9
		static let ssl: UInt32 = 1 << 11
		static let transactions: UInt32 = 1 << 13
		static let secureConnection: UInt32 = 1 << 15
		static let multiResults: UInt32 = 1 << 17
		static let pluginAuth: UInt32 = 1 << 19
		static let lengthEncodedAuth: UInt32 = 1 << 21
		static let deprecateEOF: UInt32 = 1 << 24
		/// Without these the server is too old.
		static let required = protocol41 | secureConnection | pluginAuth | lengthEncodedAuth | deprecateEOF
	}

	enum Status {
		static let inTransaction: UInt16 = 1
		static let moreResults: UInt16 = 1 << 3
		static let readOnlyTransaction: UInt16 = 1 << 13
	}

	static let greetingLimit = 1 << 16
	static let maxPacket = 0xFF_FFFF
	/// utf8mb4_general_ci.
	private static let charset: UInt8 = 45


	/// Reads the fields of a packet in order.
	struct Reader {
		let bytes: [UInt8]
		var offset = 0

		init(_ bytes: [UInt8]) { self.bytes = bytes }

		var remaining: Int { bytes.count - offset }

		mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
			guard count >= 0, count <= remaining else { throw ProtocolViolation() }
			defer { offset += count }
			return bytes[offset..<offset + count]
		}

		mutating func integer(_ size: Int) throws -> UInt64 {
			try take(size).reversed().reduce(0) { $0 << 8 | UInt64($1) }
		}

		/// A length-encoded integer; nil is the NULL of a row.
		mutating func lengthEncoded() throws -> UInt64? {
			switch try integer(1) {
			case 0xFB: nil
			case 0xFC: try integer(2)
			case 0xFD: try integer(3)
			case 0xFE: try integer(8)
			case 0xFF: throw ProtocolViolation()
			case let value: value
			}
		}

		mutating func lengthEncodedBytes() throws -> ArraySlice<UInt8>? {
			guard let length = try lengthEncoded() else { return nil }
			guard length <= UInt64(remaining) else { throw ProtocolViolation() }
			return try take(Int(length))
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

	struct Greeting {
		var serverVersion = ""
		var connectionID: UInt32 = 0
		var capabilities: UInt32 = 0
		var scramble: [UInt8] = []
		var plugin = ""

		init(_ payload: [UInt8]) throws {
			var reader = Reader(payload)
			let version = try reader.integer(1)
			if version == 0xFF { throw errorPacket(payload) }
			guard version == 10 else { throw ProtocolViolation() }
			serverVersion = String(decoding: try reader.nullTerminated(), as: UTF8.self)
			connectionID = UInt32(try reader.integer(4))
			scramble = Array(try reader.take(8))
			_ = try reader.take(1)
			capabilities = UInt32(try reader.integer(2))
			_ = try reader.take(3)
			capabilities |= UInt32(try reader.integer(2)) << 16
			let scrambleLength = Int(try reader.integer(1))
			_ = try reader.take(10)
			if capabilities & Capability.secureConnection != 0 {
				var second = Array(try reader.take(max(13, scrambleLength - 8)))
				if second.last == 0 { second.removeLast() }
				scramble += second
			}
			if capabilities & Capability.pluginAuth != 0 {
				// Some servers leave the final NUL out.
				plugin = String(decoding: reader.rest().prefix { $0 != 0 }, as: UTF8.self)
			}
		}

		/// What the client asks for. `LOCAL INFILE` and several statements in one query are
		/// never among it.
		func clientCapabilities(database: Bool, tls: Bool) -> UInt32 {
			var wanted = Capability.required | Capability.longPassword | Capability.longFlag
				| Capability.transactions | Capability.multiResults
			if database { wanted |= Capability.connectWithDatabase }
			wanted &= capabilities
			if tls { wanted |= Capability.ssl }
			return wanted
		}
	}

	private static func header(capabilities: UInt32) -> [UInt8] {
		bytes(UInt64(capabilities), 4) + bytes(1 << 24, 4) + [charset] + [UInt8](repeating: 0, count: 23)
	}

	static func sslRequest(capabilities: UInt32) -> [UInt8] { header(capabilities: capabilities) }

	static func handshakeResponse(capabilities: UInt32, user: String, authentication: [UInt8],
	                              database: String, plugin: String) -> [UInt8] {
		var payload = header(capabilities: capabilities)
		payload += Array(user.utf8) + [0]
		// Authentication data are at most a few dozen bytes.
		payload += [UInt8(authentication.count)] + authentication
		if capabilities & Capability.connectWithDatabase != 0 { payload += Array(database.utf8) + [0] }
		return payload + Array(plugin.utf8) + [0]
	}

	/// The proof of the password for `plugin`; nil for a plugin the client does not support.
	static func authentication(plugin: String, password: String, scramble: [UInt8]) -> [UInt8]? {
		let scramble = Array(scramble.prefix(20))
		switch plugin {
		case "mysql_native_password":
			guard !password.isEmpty else { return [] }
			let first = Array(Insecure.SHA1.hash(data: Array(password.utf8)))
			let second = Array(Insecure.SHA1.hash(data: first))
			return xor(first, Array(Insecure.SHA1.hash(data: scramble + second)))
		case "caching_sha2_password":
			guard !password.isEmpty else { return [] }
			let first = Array(SHA256.hash(data: Array(password.utf8)))
			let second = Array(SHA256.hash(data: first))
			return xor(first, Array(SHA256.hash(data: second + scramble)))
		default:
			return nil
		}
	}

	private static func xor(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] { zip(a, b).map { $0 ^ $1 } }

	static func bytes(_ value: UInt64, _ size: Int) -> [UInt8] {
		(0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
	}

	static func packet(_ payload: [UInt8], sequence: UInt8) -> [UInt8] {
		bytes(UInt64(payload.count), 3) + [sequence] + payload
	}

	/// The error the server reports in an `ERR` packet.
	struct ServerError: ServerReplyError {
		let code: Int
		let message: String

		/// The query was stopped by `KILL QUERY`.
		var isInterruption: Bool { code == 1317 }
		/// A lost connection shows with the next packet.
		var isFatal: Bool { false }
	}

	static func errorPacket(_ payload: [UInt8]) -> Error {
		var reader = Reader(payload)
		do {
			_ = try reader.take(1)
			let code = Int(try reader.integer(2))
			var message = reader.rest()
			// `#` and the five characters of the SQL state.
			if message.first == UInt8(ascii: "#") { message = message.dropFirst(6) }
			return ServerError(code: code, message: String(decoding: message, as: UTF8.self))
		} catch {
			return error
		}
	}

	/// The end of a statement or of its rows.
	struct OK {
		var affected: UInt64
		var status: UInt16

		init(_ payload: [UInt8]) throws {
			var reader = Reader(payload)
			_ = try reader.take(1)
			affected = try reader.lengthEncoded() ?? 0
			_ = try reader.lengthEncoded()
			status = UInt16(try reader.integer(2))
		}
	}

	struct Column {
		enum Kind { case integer, real, text, binary, bit }

		var name: String
		var kind: Kind

		init(_ payload: [UInt8]) throws {
			var reader = Reader(payload)
			// Catalog, schema, table, original table.
			for _ in 0..<4 { _ = try reader.lengthEncodedBytes() }
			name = String(decoding: try reader.lengthEncodedBytes() ?? [], as: UTF8.self)
			_ = try reader.lengthEncodedBytes()
			_ = try reader.lengthEncoded()
			let charset = try reader.integer(2)
			_ = try reader.take(4)
			switch try reader.integer(1) {
			case 1, 2, 3, 8, 9, 13: kind = .integer
			case 4, 5: kind = .real
			case 16: kind = .bit
			// Strings and blobs of the binary character set, and geometries.
			case 15, 249...254: kind = charset == 63 ? .binary : .text
			case 255: kind = .binary
			default: kind = .text
			}
		}
	}

	/// A row of the text protocol; adds the bytes kept to `size`.
	static func row(_ payload: [UInt8], columns: [Column], size: inout Int) throws -> [DatabaseValue] {
		var reader = Reader(payload)
		return try columns.map { column in
			guard let bytes = try reader.lengthEncodedBytes() else { return .null }
			let kept = min(bytes.count, DatabaseLimits.text)
			if column.kind == .binary {
				size += 8
				return .blob(bytes.count)
			}
			size += kept
			if column.kind == .bit {
				return .integer(Int64(bitPattern: bytes.reduce(0) { $0 << 8 | UInt64($1) }))
			}
			let text = String(decoding: bytes.prefix(kept), as: UTF8.self)
			switch column.kind {
			// An unsigned value past `Int64` stays text.
			case .integer: return Int64(text).map(DatabaseValue.integer) ?? .text(text)
			case .real: return Double(text).map(DatabaseValue.real) ?? .text(text)
			default: return .text(kept < bytes.count ? text + "…" : text)
			}
		}
	}
}
