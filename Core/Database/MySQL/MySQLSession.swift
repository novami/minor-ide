import Foundation
import os

/// A connection to a MySQL or MariaDB server. A read-only session asks the server for read-only
/// transactions before every statement and rolls back a transaction opened for writing; the
/// privileges of the database user remain the real boundary.
nonisolated public final class MySQLSession: DatabaseSession, @unchecked Sendable {
	/// How long a stopped statement may take to end before the connection is dropped.
	private static let killTimeout = DispatchTimeInterval.seconds(5)
	private static let systemSchemas = "('information_schema', 'mysql', 'performance_schema', 'sys')"

	private struct State {
		/// `cancel` raises it; work started before then stops.
		var generation = 0
		/// The generation the running work started in; nil while idle.
		var active: Int?
		var closed = false
		/// The last queued work, which the next one waits for.
		var tail: Task<Void, Never>?
		/// A `KILL QUERY` on its way; it must not hit the statement after.
		var kill: Task<Void, Never>?
	}

	public let isWritable: Bool
	private let options: MySQLOptions
	private let transport: MySQLTransport
	private let connectionID: UInt32
	private let state = OSAllocatedUnfairLock(initialState: State())

	private init(options: MySQLOptions, transport: MySQLTransport, connectionID: UInt32, writable: Bool) {
		self.options = options
		self.transport = transport
		self.connectionID = connectionID
		isWritable = writable
	}

	public var isOpen: Bool { state.withLock { !$0.closed } }

	/// Whether the connection is encrypted.
	var isEncrypted: Bool { transport.isEncrypted }

	// MARK: Connecting

	public static func open(_ options: MySQLOptions, writable: Bool) async throws -> MySQLSession {
		do {
			let (transport, id) = try await authenticated(options)
			return MySQLSession(options: options, transport: transport, connectionID: id, writable: writable)
		} catch {
			throw readable(error)
		}
	}

	private static func authenticated(_ options: MySQLOptions) async throws -> (MySQLTransport, UInt32) {
		let (transport, greeting) = try await MySQLTransport.connect(options)
		do {
			// A server that stops answering during the sign-in.
			let timer = DispatchWorkItem { transport.cancel() }
			DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(15), execute: timer)
			defer { timer.cancel() }
			try await withTaskCancellationHandler {
				try await signIn(transport, greeting, options)
			} onCancel: {
				transport.cancel()
			}
			return (transport, greeting.connectionID)
		} catch {
			transport.cancel()
			try Task.checkCancellation()
			throw error
		}
	}

	private static func signIn(_ transport: MySQLTransport, _ greeting: MySQLProtocol.Greeting,
	                           _ options: MySQLOptions) async throws {
		let required = MySQLProtocol.Capability.required
		guard greeting.capabilities & required == required else { throw DatabaseError(Strings.database.serverTooOld) }
		// An unknown default is answered by the server with the plugin of the user.
		var plugin = greeting.plugin
		var proof = MySQLProtocol.authentication(plugin: plugin, password: options.password, scramble: greeting.scramble)
		if proof == nil {
			plugin = "mysql_native_password"
			proof = MySQLProtocol.authentication(plugin: plugin, password: options.password, scramble: greeting.scramble)
		}
		let capabilities = greeting.clientCapabilities(database: !options.database.isEmpty, tls: transport.isEncrypted)
		try await transport.write(MySQLProtocol.handshakeResponse(
			capabilities: capabilities, user: options.user, authentication: proof ?? [],
			database: options.database, plugin: plugin))
		var switched = false
		while true {
			let reply = try await transport.read()
			switch reply.first {
			case 0x00:
				return
			case 0xFF:
				throw MySQLProtocol.errorPacket(reply)
			case 0xFE where !switched:
				switched = true
				var reader = MySQLProtocol.Reader(reply)
				_ = try reader.take(1)
				plugin = String(decoding: try reader.nullTerminated(), as: UTF8.self)
				var scramble = Array(reader.rest())
				if scramble.last == 0 { scramble.removeLast() }
				guard let answer = MySQLProtocol.authentication(plugin: plugin, password: options.password, scramble: scramble) else {
					throw DatabaseError(Strings.database.unsupportedAuthentication(plugin: plugin))
				}
				try await transport.write(answer)
			// The cached password was accepted; `OK` follows.
			case 0x01 where plugin == "caching_sha2_password" && reply == [1, 3]:
				continue
			// The server wants the password itself, which only goes through TLS.
			case 0x01 where plugin == "caching_sha2_password" && reply == [1, 4]:
				guard transport.isEncrypted else { throw DatabaseError(Strings.database.passwordNeedsTLS) }
				try await transport.write(Array(options.password.utf8) + [0])
			default:
				throw MySQLProtocol.Malformed()
			}
		}
	}

	/// What the user is told; a server's own words stay as they are.
	private static func readable(_ error: Error) -> Error {
		switch error {
		case is DatabaseError, is CancellationError, is CocoaError: error
		case let error as MySQLProtocol.ServerError: DatabaseError(error.message)
		case is MySQLProtocol.Malformed: DatabaseError(Strings.database.protocolError)
		default: DatabaseError(Strings.database.connectionLost(reason: error.localizedDescription))
		}
	}

	// MARK: Order and cancelling

	public func cancel() {
		state.withLock { state in
			let running = state.active == state.generation && !state.closed
			state.generation += 1
			// Stored under the same lock, so the next statement cannot start unaware of it.
			if running, let target = state.active { state.kill = kill(generation: target) }
		}
	}

	/// Stops the statement of the work started in `generation` from a connection of its own.
	private func kill(generation target: Int) -> Task<Void, Never> {
		Task.detached { [options, connectionID, transport, weak self] in
			// Drops the connection if the statement does not end.
			let timer = DispatchWorkItem {
				guard let self, self.state.withLock({ $0.active == target }) else { return }
				transport.cancel()
			}
			DispatchQueue.global().asyncAfter(deadline: .now() + Self.killTimeout, execute: timer)
			do {
				let (side, _) = try await Self.authenticated(options)
				defer { side.quit() }
				try await side.send(command: [3] + Array("KILL QUERY \(connectionID)".utf8))
				_ = try await side.read()
			} catch {
				transport.cancel()
			}
		}
	}

	public func close() {
		let (wasOpen, idle) = state.withLock { state in
			defer {
				state.closed = true
				state.generation += 1
			}
			return (!state.closed, state.active == nil)
		}
		guard wasOpen else { return }
		// An open transaction is rolled back by the server.
		if idle { transport.quit() } else { transport.cancel() }
	}

	private var isCancelled: Bool { state.withLock { $0.closed || $0.generation != $0.active } }

	/// Runs `work` after the work queued before it. `since`: the generation `cancel` has to leave
	/// alone for the work to start; nil for work a `cancel` stops only while it runs.
	private func perform<T: Sendable>(since: Int? = nil, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
		let task: Task<T, Error> = state.withLock { state in
			let previous = state.tail
			let task = Task.detached { () throws -> T in
				await previous?.value
				await self.state.withLock { $0.kill }?.value
				self.state.withLock { $0.active = since ?? $0.generation }
				defer { self.state.withLock { $0.active = nil } }
				guard !self.isCancelled else { throw CancellationError() }
				do {
					let value = try await work()
					guard !self.isCancelled else { throw CancellationError() }
					return value
				} catch let error as MySQLProtocol.ServerError {
					if error.code == MySQLProtocol.ServerError.interrupted && self.isCancelled { throw CancellationError() }
					throw Self.readable(error)
				} catch is CancellationError {
					throw CancellationError()
				} catch let error as DatabaseError {
					throw error
				} catch {
					// The place in the protocol is lost.
					let cancelled = self.isCancelled
					self.close()
					throw cancelled ? CancellationError() : Self.readable(error)
				}
			}
			state.tail = Task { _ = await task.result }
			return task
		}
		return try await task.value
	}

	// MARK: Statements

	/// Sends one statement and reads its results.
	private func query(_ sql: String, limit: Int, into result: inout QueryResult) async throws -> UInt16 {
		try await transport.send(command: [3] + Array(sql.utf8))
		while true {
			let first = try await transport.read()
			let status: UInt16
			switch first.first {
			case 0x00:
				let ok = try MySQLProtocol.OK(first)
				result.changes += Int(clamping: ok.affected)
				status = ok.status
			case 0xFF:
				throw MySQLProtocol.errorPacket(first)
			// `LOCAL INFILE` was not offered; a server asking for a file anyway is not obeyed.
			case 0xFB, nil:
				throw MySQLProtocol.Malformed()
			default:
				status = try await rows(first, limit: limit, into: &result)
			}
			if status & MySQLProtocol.Status.moreResults == 0 { return status }
		}
	}

	private func rows(_ first: [UInt8], limit: Int, into result: inout QueryResult) async throws -> UInt16 {
		var reader = MySQLProtocol.Reader(first)
		guard let count = try reader.lengthEncoded(), count <= 65_535 else { throw MySQLProtocol.Malformed() }
		var columns: [MySQLProtocol.Column] = []
		for _ in 0..<count { columns.append(try MySQLProtocol.Column(try await transport.read())) }
		result.columns = columns.map(\.name)
		result.rows = []
		result.truncated = false
		var bytes = 0
		while true {
			let packet = try await transport.read()
			if packet.first == 0xFF { throw MySQLProtocol.errorPacket(packet) }
			if packet.first == 0xFE && packet.count < MySQLProtocol.maxPacket { return try MySQLProtocol.OK(packet).status }
			// Rows past the limit are read and dropped, so the connection stays usable.
			if result.rows.count < limit && bytes < DatabaseLimits.resultBytes {
				result.rows.append(try MySQLProtocol.row(packet, columns: columns, size: &bytes))
			} else {
				result.truncated = true
			}
		}
	}

	public func run(_ sql: String, limit: Int) async throws -> QueryResult {
		let bytes = Array(sql.utf8)
		let statements = SQLStatements.mysqlTexts(in: sql)
		return try await perform(since: state.withLock { $0.generation }) {
			var result = QueryResult()
			guard !bytes.contains(0) else { throw DatabaseError(Strings.database.nulCharacter) }
			for statement in statements {
				guard !self.isCancelled else { throw CancellationError() }
				var ignored = QueryResult()
				// A statement before may have switched the session back.
				if !self.isWritable { _ = try await self.query("SET SESSION TRANSACTION READ ONLY", limit: 0, into: &ignored) }
				var single = QueryResult()
				let status = try await self.query(statement, limit: limit, into: &single)
				if !self.isWritable, status & MySQLProtocol.Status.inTransaction != 0,
				   status & MySQLProtocol.Status.readOnlyTransaction == 0 {
					_ = try await self.query("ROLLBACK", limit: 0, into: &ignored)
					throw DatabaseError(Strings.database.writeTransactionRefused)
				}
				if !single.columns.isEmpty {
					result.columns = single.columns
					result.rows = single.rows
					result.truncated = single.truncated
				} else if !["set", "begin", "start", "commit", "rollback"].contains(SQLStatements.keyword(of: statement)) {
					result.wrote = true
				}
				result.changes += single.changes
				result.inTransaction = status & MySQLProtocol.Status.inTransaction != 0
			}
			return result
		}
	}

	// MARK: Schema

	private func read(_ sql: String) async throws -> [[DatabaseValue]] {
		var result = QueryResult()
		_ = try await query(sql, limit: .max, into: &result)
		return result.rows
	}

	private static func string(_ value: DatabaseValue) -> String {
		switch value {
		case .text(let text): text
		case .integer(let number): String(number)
		default: ""
		}
	}

	/// Tables of the current database; without one, of all databases but the server's own.
	public func tables() async throws -> [SchemaTable] {
		try await perform {
			let sql = """
			SELECT TABLE_NAME, TABLE_TYPE, IF(DATABASE() IS NULL, TABLE_SCHEMA, NULL) FROM information_schema.TABLES
			WHERE IF(DATABASE() IS NULL, TABLE_SCHEMA NOT IN \(Self.systemSchemas), TABLE_SCHEMA = DATABASE())
			ORDER BY TABLE_SCHEMA, TABLE_TYPE LIKE '%VIEW', TABLE_NAME
			"""
			return try await self.read(sql).map { row in
				SchemaTable(name: Self.string(row[0]), isView: Self.string(row[1]).hasSuffix("VIEW"),
				            schema: row[2] == .null ? nil : Self.string(row[2]))
			}
		}
	}

	public func columns(of table: SchemaTable) async throws -> [SchemaColumn] {
		let sql = "SHOW COLUMNS FROM " + Self.identifier(table)
		return try await perform {
			try await self.read(sql).map { row in
				SchemaColumn(name: Self.string(row[0]), type: Self.string(row[1]),
				             notNull: Self.string(row[2]) == "NO", primaryKey: Self.string(row[3]) == "PRI")
			}
		}
	}

	private static func identifier(_ table: SchemaTable) -> String {
		[table.schema, table.name].compactMap { $0 }
			.map { "`" + $0.replacingOccurrences(of: "`", with: "``") + "`" }
			.joined(separator: ".")
	}

	/// Limited just past the largest row limit, so the server does not send a whole large table.
	public func selectAll(from table: SchemaTable) -> String {
		"SELECT * FROM " + Self.identifier(table) + " LIMIT \(DatabaseLimits.tableRows + 1);"
	}
}
