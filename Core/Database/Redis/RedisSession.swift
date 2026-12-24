import Foundation
import Network
import os

/// A connection to a Redis or Valkey server. A read-only session sends only commands known to change
/// nothing. The rules of the server's user (ACL) remain the real boundary.
nonisolated public final class RedisSession: DatabaseSession {
	/// The most keys that are listed.
	public static let maxKeys = 10_000
	private static let maxBulk = 128 << 20, maxDepth = 32, maxLine = 1 << 20
	/// A reply may not be longer, whatever its parts say.
	private static let maxReply = 256 << 20

	public let isWritable: Bool
	private let socket: ServerSocket
	private let queue: SessionQueue
	private let database: Int
	private let state = OSAllocatedUnfairLock(initialState: (inTransaction: false, hasMoreKeys: false, hasSelected: false))

	private init(socket: ServerSocket, database: Int, writable: Bool) {
		(self.socket, self.database, isWritable) = (socket, database, writable)
		// Nothing stops a running command from another connection, so this one is dropped.
		queue = SessionQueue(interrupt: { socket.cancel() }, drop: { socket.cancel() },
		                     quit: { socket.close(sending: RedisReply.encoded([Array("QUIT".utf8)])) })
	}

	public var isOpen: Bool { queue.isOpen }
	/// Whether the last list of keys is not whole.
	public var hasMoreKeys: Bool { state.withLock { $0.hasMoreKeys } }
	public func cancel() { queue.cancel() }
	public func close() { queue.close() }

	// MARK: Connecting

	public static func open(_ options: ServerOptions, writable: Bool) async throws -> RedisSession {
		guard let database = options.database.isEmpty ? 0 : Int(options.database), database >= 0 else { throw DatabaseError(Strings.database.redisDatabaseNumber) }
		do {
			let socket = try await connect(options)
			do {
				try await socket.withDeadline {
					// A user without a password is asked for too, the server would otherwise let in the default one.
					if !options.password.isEmpty || !options.user.isEmpty {
						let user = options.user.isEmpty ? [] : [options.user]
						try await check(socket, ["AUTH"] + user + [options.password], needsPassword: options.password.isEmpty)
					}
					// Also asks a server without TLS or a password whether it is Redis at all.
					try await check(socket, ["SELECT", String(database)])
				}
				return RedisSession(socket: socket, database: database, writable: writable)
			} catch {
				socket.cancel()
				try Task.checkCancellation()
				throw error
			}
		} catch {
			throw SessionQueue.readable(error)
		}
	}

	/// Over TLS unless the server is on this Mac and no authority file is chosen. Redis has no way to ask for TLS
	/// on a plain connection, it listens for each on a port of its own.
	private static func connect(_ options: ServerOptions) async throws -> ServerSocket {
		if options.isLoopback, options.caFile == nil { return try await ServerSocket.connect(options, .tcp) }
		let tls = try ServerTLS(options)
		do {
			return try await ServerSocket.connect(options, NWParameters(tls: tls.options))
		} catch {
			try Task.checkCancellation()
			if let reason = tls.rejection { throw DatabaseError(Strings.database.certificateRejected(reason: reason)) }
			// The port answers, but not with TLS.
			if let plain = try? await ServerSocket.connect(options, .tcp) {
				plain.cancel()
				throw DatabaseError(Strings.database.serverWithoutTLS)
			}
			throw error
		}
	}

	private static func check(_ socket: ServerSocket, _ command: [String], needsPassword: Bool = false) async throws {
		try await socket.send(RedisReply.encoded(command.map { Array($0.utf8) }))
		guard case .error(let message) = try await read(socket) else { return }
		throw DatabaseError(message.hasPrefix("NOAUTH") || needsPassword && message.hasPrefix("WRONGPASS") ? Strings.database.passwordRequired : message)
	}

	// MARK: Protocol

	private static func read(_ socket: ServerSocket) async throws -> RedisReply {
		var budget = maxReply
		return try await read(socket, depth: 0, &budget)
	}

	private static func read(_ socket: ServerSocket, depth: Int, _ budget: inout Int) async throws -> RedisReply {
		let line = try await socket.readLine(limit: maxLine)
		// With the memory an item takes, a server could otherwise send millions of empty ones.
		budget -= line.count + 32
		guard let type = line.first, depth < maxDepth, budget > 0 else { throw ProtocolViolation() }
		let rest = String(decoding: line.dropFirst(), as: UTF8.self)
		switch type {
		case UInt8(ascii: "+"): return .text(rest)
		case UInt8(ascii: "-"): return .error(rest)
		case UInt8(ascii: ":"):
			guard let number = Int64(rest) else { throw ProtocolViolation() }
			return .integer(number)
		case UInt8(ascii: "$"):
			guard let count = Int(rest), count >= -1, count <= maxBulk else { throw ProtocolViolation() }
			if count == -1 { return .bulk(nil) }
			budget -= count
			guard budget > 0 else { throw ProtocolViolation() }
			return .bulk(Array(try await socket.read(count + 2).dropLast(2)))
		case UInt8(ascii: "*"):
			guard let count = Int(rest), count >= -1 else { throw ProtocolViolation() }
			if count == -1 { return .array(nil) }
			var items: [RedisReply] = []
			items.reserveCapacity(min(count, 10_000))
			for _ in 0..<count { items.append(try await read(socket, depth: depth + 1, &budget)) }
			return .array(items)
		default: throw ProtocolViolation()
		}
	}

	/// Sends all commands at once and reads their replies in order.
	private func ask(_ commands: [[[UInt8]]]) async throws -> [RedisReply] {
		try await socket.send(commands.flatMap(RedisReply.encoded))
		var replies: [RedisReply] = []
		for _ in commands { replies.append(try await Self.read(socket)) }
		return replies
	}

	private static func words(_ text: String, _ rest: [[UInt8]] = []) -> [[UInt8]] { text.split(separator: " ").map { Array($0.utf8) } + rest }

	// MARK: Keys

	/// The keys, with their types in `detail`.
	public func tables() async throws -> [SchemaTable] {
		try await queue.perform { [self] in
			var keys: Set<[UInt8]> = [], cursor = Array("0".utf8)
			repeat {
				guard !queue.isCancelled else { throw CancellationError() }
				let reply = try await ask([Self.words("SCAN", [cursor] + Self.words("COUNT 1000"))])[0]
				if case .error(let message) = reply { throw RedisServerError(message: message) }
				guard reply.elements.count == 2, let next = reply.elements[0].bytes else { throw ProtocolViolation() }
				// A key may come more than once.
				keys.formUnion(reply.elements[1].elements.compactMap(\.bytes))
				cursor = next
			} while cursor != Array("0".utf8) && keys.count < Self.maxKeys
			let isWhole = cursor == Array("0".utf8) && keys.count <= Self.maxKeys
			state.withLock { $0.hasMoreKeys = !isWhole }
			let sorted = keys.sorted { $0.lexicographicallyPrecedes($1) }.prefix(Self.maxKeys)
			var tables: [SchemaTable] = []
			for start in stride(from: 0, to: sorted.count, by: 1000) {
				guard !queue.isCancelled else { throw CancellationError() }
				let part = Array(sorted[start..<min(start + 1000, sorted.count)])
				for (key, type) in zip(part, try await ask(part.map { Self.words("TYPE", [$0]) })) {
					// Expired meanwhile.
					guard case .text(let type) = type, type != "none" else { continue }
					let quoted = RedisCommand.quoted(key)
					tables.append(SchemaTable(name: String(validating: key, as: UTF8.self) ?? quoted, detail: type, reference: quoted))
				}
			}
			return tables
		}
	}

	/// What is known about a key: when it expires, its length, memory and encoding.
	public func columns(of table: SchemaTable) async throws -> [SchemaColumn] {
		guard let key = RedisCommand.arguments((table.reference ?? RedisCommand.quoted(Array(table.name.utf8))).utf8)?.first else { return [] }
		return try await queue.perform { [self] in
			let length = Self.lengths[table.detail]
			let replies = try await ask([Self.words("PTTL", [key]), Self.words(length ?? "EXISTS", [key]), Self.words("MEMORY USAGE", [key]), Self.words("OBJECT ENCODING", [key])])
			var facts: [(String, String)] = []
			if case .integer(let left) = replies[0], left != -2 { facts.append((Strings.database.redisExpires, left < 0 ? Strings.database.redisNever : Self.duration(milliseconds: left))) }
			if length != nil, case .integer(let count) = replies[1] { facts.append((Strings.database.redisLength, count.formatted())) }
			if case .integer(let size) = replies[2] { facts.append((Strings.database.redisMemory, ByteCountFormatter.string(fromByteCount: size, countStyle: .memory))) }
			if let encoding = replies[3].bytes { facts.append((Strings.database.redisEncoding, String(decoding: encoding, as: UTF8.self))) }
			return facts.map { SchemaColumn(name: $0.0, type: $0.1, notNull: false, primaryKey: false) }
		}
	}

	private static let lengths = ["string": "STRLEN", "hash": "HLEN", "list": "LLEN", "set": "SCARD", "zset": "ZCARD", "stream": "XLEN"]

	private static func duration(milliseconds: Int64) -> String {
		let formatter = DateComponentsFormatter()
		formatter.unitsStyle = .abbreviated
		formatter.maximumUnitCount = 2
		return formatter.string(from: Double(milliseconds) / 1000) ?? String(milliseconds / 1000)
	}

	public func indexes(of table: SchemaTable) async throws -> [SchemaObject] { [] }
	public func foreignKeys(of table: SchemaTable) async throws -> [SchemaObject] { [] }

	public func structures() async throws -> [TableStructure] { [] }
	public func triggers(of table: SchemaTable) async throws -> [SchemaObject] { [] }

	/// The command that reads a key. Sets and hashes are read by scanning, which does not hold up the server.
	public func selectAll(from table: SchemaTable) -> String {
		let key = table.reference ?? RedisCommand.quoted(Array(table.name.utf8)), count = DatabaseLimits.tableRows
		return switch table.detail {
		case "string": "GET \(key)"
		case "hash": "HSCAN \(key) 0 COUNT \(count)"
		case "set": "SSCAN \(key) 0 COUNT \(count)"
		case "list": "LRANGE \(key) 0 \(count)"
		case "zset": "ZRANGE \(key) 0 \(count) WITHSCORES"
		case "stream": "XRANGE \(key) - + COUNT \(count)"
		case "ReJSON-RL": "JSON.GET \(key)"
		default: "TYPE \(key)"
		}
	}

	// MARK: Commands

	public func run(_ text: String, limit: Int) async throws -> QueryResult {
		let bytes = Array(text.utf8)
		var commands: [[[UInt8]]] = []
		// Nothing runs when a later line cannot.
		for range in RedisCommand.ranges(in: text) {
			let line = String(decoding: bytes[range], as: UTF8.self)
			guard let arguments = RedisCommand.arguments(bytes[range]) else { throw DatabaseError(Strings.database.redisUnclosedQuote(command: line)) }
			let name = RedisCommand.name(arguments)
			guard !RedisCommand.isUnsupported(arguments) else { throw DatabaseError(Strings.database.redisUnsupported(command: name)) }
			guard isWritable || RedisCommand.isReadOnly(arguments) else { throw DatabaseError(Strings.database.redisReadOnly(command: name)) }
			commands.append(arguments)
		}
		let list = commands
		return try await queue.perform(since: queue.generation) { [self] in
			var result = QueryResult()
			for arguments in list {
				guard !queue.isCancelled else { throw CancellationError() }
				let name = RedisCommand.name(arguments), reply = try await ask([arguments])[0]
				// A failed EXEC ends the transaction too.
				if ["EXEC", "DISCARD"].contains(name) { state.withLock { $0.inTransaction = false } }
				if case .error(let message) = reply {
					try await selectOwn()
					throw RedisServerError(message: message)
				}
				let wrote = result.wrote || !RedisCommand.isReadOnly(arguments)
				result = reply.table(for: arguments, limit: limit)
				result.wrote = wrote
				if name == "SELECT" { state.withLock { $0.hasSelected = true } }
				if name == "MULTI" { state.withLock { $0.inTransaction = true } }
			}
			result.inTransaction = state.withLock { $0.inTransaction }
			try await selectOwn()
			return result
		}
	}

	/// The next commands and the list of keys belong to the database of the connection. A `SELECT` in a
	/// transaction counts only once that ends, maybe in a later run.
	private func selectOwn() async throws {
		guard state.withLock({ $0.hasSelected && !$0.inTransaction }) else { return }
		_ = try await ask([Self.words("SELECT \(database)")])
		state.withLock { $0.hasSelected = false }
	}
}
