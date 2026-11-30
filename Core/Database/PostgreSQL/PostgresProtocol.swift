import Foundation

/// The parts of the PostgreSQL protocol (version 3.0) the client needs.
nonisolated enum PostgresProtocol {
	private static let version: UInt32 = 196_608
	private static let sslCode: UInt32 = 80_877_103
	private static let cancelCode: UInt32 = 80_877_102

	/// Reads the big-endian fields of a message in order.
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

		mutating func int16() throws -> Int { try take(2).reduce(0) { $0 << 8 | Int($1) } }

		mutating func uint32() throws -> UInt32 { try take(4).reduce(0) { $0 << 8 | UInt32($1) } }

		mutating func int32() throws -> Int { Int(Int32(bitPattern: try uint32())) }

		mutating func string() throws -> String {
			guard let end = bytes[offset...].firstIndex(of: 0) else { throw ProtocolViolation() }
			defer { offset = end + 1 }
			return String(decoding: bytes[offset..<end], as: UTF8.self)
		}

		mutating func rest() -> ArraySlice<UInt8> {
			defer { offset = bytes.count }
			return bytes[offset...]
		}
	}

	// MARK: Messages of the client

	static func int16(_ value: Int) -> [UInt8] { [UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)] }

	static func int32(_ value: UInt32) -> [UInt8] {
		[24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }
	}

	private static func string(_ value: String) -> [UInt8] { Array(value.utf8) + [0] }

	/// A message of `type`; the length counts itself.
	static func message(_ type: Character, _ payload: [UInt8] = []) -> [UInt8] {
		[type.asciiValue ?? 0] + int32(UInt32(payload.count + 4)) + payload
	}

	/// The first messages of a connection have no type.
	private static func untyped(_ payload: [UInt8]) -> [UInt8] { int32(UInt32(payload.count + 4)) + payload }

	static var sslRequest: [UInt8] { untyped(int32(sslCode)) }

	static func cancelRequest(processID: UInt32, key: [UInt8]) -> [UInt8] {
		untyped(int32(cancelCode) + int32(processID) + key)
	}

	static func startup(user: String, database: String) -> [UInt8] {
		var parameters = ["user", user, "client_encoding", "UTF8"]
		// Without one the server takes the database named like the user.
		if !database.isEmpty { parameters += ["database", database] }
		return untyped(int32(version) + parameters.flatMap(string) + [0])
	}

	static func saslInitial(mechanism: String, data: [UInt8]) -> [UInt8] {
		message("p", string(mechanism) + int32(UInt32(data.count)) + data)
	}

	/// One statement with its text parameters, all its rows and the end of the exchange. The
	/// server refuses a text holding more than one statement.
	static func query(_ sql: String, parameters: [String]) -> [UInt8] {
		var bind: [UInt8] = [0, 0] + int16(0) + int16(parameters.count)
		for value in parameters {
			bind += int32(UInt32(value.utf8.count)) + Array(value.utf8)
		}
		// All result columns as text.
		bind += int16(0)
		return message("P", [0] + string(sql) + int16(0))
			+ message("B", bind)
			+ message("D", [UInt8(ascii: "P"), 0])
			+ message("E", [0] + int32(0))
			+ message("S")
	}

	// MARK: Messages of the server

	/// The error a server reports.
	struct ServerError: ServerReplyError {
		let code: String
		let message: String
		let isFatal: Bool

		/// `query_canceled`.
		var isInterruption: Bool { code == "57014" }

		init(_ payload: [UInt8]) throws {
			var reader = Reader(payload)
			var fields: [UInt8: String] = [:]
			while true {
				let field = try reader.take(1).first ?? 0
				if field == 0 { break }
				fields[field] = try reader.string()
			}
			func field(_ name: Character) -> String? { fields[name.asciiValue ?? 0] }
			code = field("C") ?? ""
			let severity = field("V") ?? field("S")
			isFatal = severity == "FATAL" || severity == "PANIC"
			message = [field("M"), field("D"), field("H")].compactMap { $0 }.joined(separator: " ")
		}
	}

	struct Column {
		enum Kind { case integer, real, binary, text }

		var name: String
		var kind: Kind

		/// The columns of a `RowDescription`.
		static func list(_ payload: [UInt8]) throws -> [Column] {
			var reader = Reader(payload)
			let count = try reader.int16()
			return try (0..<count).map { _ in
				let name = try reader.string()
				// Table and attribute number.
				_ = try reader.take(6)
				let type = try reader.uint32()
				// Size, modifier and format.
				_ = try reader.take(8)
				let kind: Kind = switch type {
				case 20, 21, 23, 26: .integer
				case 700, 701: .real
				case 17: .binary
				default: .text
				}
				return Column(name: name, kind: kind)
			}
		}
	}

	/// A `DataRow` of text values; adds the bytes kept to `size`.
	static func row(_ payload: [UInt8], columns: [Column], size: inout Int) throws -> [DatabaseValue] {
		var reader = Reader(payload)
		guard try reader.int16() == columns.count else { throw ProtocolViolation() }
		return try columns.map { column in
			let length = try reader.int32()
			if length == -1 { return .null }
			let bytes = try reader.take(length)
			let kept = min(bytes.count, DatabaseLimits.text)
			// `\x` and two digits for each byte.
			if column.kind == .binary && bytes.starts(with: Array("\\x".utf8)) {
				size += 8
				return .blob((bytes.count - 2) / 2)
			}
			size += kept
			let text = String(decoding: bytes.prefix(kept), as: UTF8.self)
			switch column.kind {
			case .integer: return Int64(text).map(DatabaseValue.integer) ?? .text(text)
			case .real: return Double(text).map(DatabaseValue.real) ?? .text(text)
			default: return .text(kept < bytes.count ? text + "…" : text)
			}
		}
	}

	/// What the tag of a finished statement, such as `INSERT 0 3`, says about it.
	static func effect(tag: String, hasColumns: Bool) -> (changes: Int, wrote: Bool) {
		let words = tag.split(separator: " ")
		let command = words.first.map(String.init) ?? ""
		if ["INSERT", "UPDATE", "DELETE", "MERGE"].contains(command) {
			return (words.last.flatMap { Int($0) } ?? 0, true)
		}
		if command == "COPY" { return (words.last.flatMap { Int($0) } ?? 0, true) }
		let harmless = ["", "SET", "RESET", "BEGIN", "START", "COMMIT", "ROLLBACK", "SAVEPOINT", "RELEASE", "SHOW"]
		return (0, !hasColumns && !harmless.contains(command))
	}
}
