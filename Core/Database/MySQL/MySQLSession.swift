import Foundation

/// A connection to a MySQL or MariaDB server. A read-only session asks the server for read-only
/// transactions before every statement and rolls back a transaction opened for writing. The
/// privileges of the database user remain the real boundary.
nonisolated public final class MySQLSession: DatabaseSession {
	private static let systemSchemas = "('information_schema', 'mysql', 'performance_schema', 'sys')"

	public let isWritable: Bool
	private let transport: MySQLTransport
	private let queue: SessionQueue

	private init(options: ServerOptions, transport: MySQLTransport, connectionID: UInt32, writable: Bool) {
		self.transport = transport
		queue = SessionQueue(
			interrupt: { try await Self.kill(connectionID, options) },
			drop: { transport.cancel() },
			quit: { transport.quit() })
		isWritable = writable
	}

	public var isOpen: Bool { queue.isOpen }

	/// Whether the connection is encrypted.
	var isEncrypted: Bool { transport.isEncrypted }

	// MARK: Connecting

	public static func open(_ options: ServerOptions, writable: Bool) async throws -> MySQLSession {
		do {
			let (transport, id) = try await authenticated(options)
			return MySQLSession(options: options, transport: transport, connectionID: id, writable: writable)
		} catch {
			throw SessionQueue.readable(error)
		}
	}

	private static func authenticated(_ options: ServerOptions) async throws -> (MySQLTransport, UInt32) {
		let (transport, greeting) = try await MySQLTransport.connect(options)
		do {
			try await transport.withDeadline { try await signIn(transport, greeting, options) }
			return (transport, greeting.connectionID)
		} catch {
			transport.cancel()
			try Task.checkCancellation()
			throw error
		}
	}

	private static func signIn(_ transport: MySQLTransport, _ greeting: MySQLProtocol.Greeting,
	                           _ options: ServerOptions) async throws {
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
			let reply = try await transport.read(limit: MySQLProtocol.greetingLimit)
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
			// The cached password was accepted. `OK` follows.
			case 0x01 where plugin == "caching_sha2_password" && reply == [1, 3]:
				continue
			// The server wants the password itself, which only goes through TLS.
			case 0x01 where plugin == "caching_sha2_password" && reply == [1, 4]:
				guard transport.isEncrypted else { throw DatabaseError(Strings.database.passwordNeedsTLS) }
				try await transport.write(Array(options.password.utf8) + [0])
			default:
				throw ProtocolViolation()
			}
		}
	}

	// MARK: Cancelling

	/// Stops the statement of the connection from a connection of its own.
	private static func kill(_ connectionID: UInt32, _ options: ServerOptions) async throws {
		let (side, _) = try await authenticated(options)
		defer { side.quit() }
		try await side.send(command: [3] + Array("KILL QUERY \(connectionID)".utf8))
		_ = try await side.read()
	}

	public func cancel() { queue.cancel() }

	public func close() { queue.close() }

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
				result.changes = Self.added(result.changes, Int(clamping: ok.affected))
				status = ok.status
			case 0xFF:
				throw MySQLProtocol.errorPacket(first)
			// `LOCAL INFILE` was not offered, a server asking for a file anyway is not obeyed.
			case 0xFB, nil:
				throw ProtocolViolation()
			default:
				status = try await rows(first, limit: limit, into: &result)
			}
			if status & MySQLProtocol.Status.moreResults == 0 { return status }
		}
	}

	private func rows(_ first: [UInt8], limit: Int, into result: inout QueryResult) async throws -> UInt16 {
		var reader = MySQLProtocol.Reader(first)
		guard let count = try reader.lengthEncoded(), count <= 65_535 else { throw ProtocolViolation() }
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
		return try await queue.perform(since: queue.generation) {
			var result = QueryResult()
			guard !bytes.contains(0) else { throw DatabaseError(Strings.database.nulCharacter) }
			for statement in statements {
				guard !self.queue.isCancelled else { throw CancellationError() }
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
				result.changes = Self.added(result.changes, single.changes)
				result.inTransaction = status & MySQLProtocol.Status.inTransaction != 0
			}
			return result
		}
	}

	// MARK: Schema

	private func read(_ sql: String) async throws -> [[DatabaseValue]] {
		var result = QueryResult()
		_ = try await query(sql, limit: .max, into: &result)
		return schemaRows(result.rows)
	}

	private static func string(_ value: DatabaseValue) -> String {
		switch value {
		case .text(let text): text
		case .integer(let number): String(number)
		default: ""
		}
	}

	/// Tables of the current database. Without one, of all databases but the server's own.
	public func tables() async throws -> [SchemaTable] {
		try await queue.perform {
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
		return try await queue.perform {
			try await self.read(sql).map { row in
				SchemaColumn(name: Self.string(row[0]), type: Self.string(row[1]),
				             notNull: Self.string(row[2]) == "NO", primaryKey: Self.string(row[3]) == "PRI")
			}
		}
	}

	/// The schema of `table` for information_schema, the current database when it names none.
	private static func schemaSQL(_ table: SchemaTable) -> String {
		table.schema.map(literal) ?? "DATABASE()"
	}

	private static func literal(_ text: String) -> String {
		"'" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "''") + "'"
	}

	public func indexes(of table: SchemaTable) async throws -> [SchemaObject] {
		let sql = """
		SELECT INDEX_NAME, NON_UNIQUE, GROUP_CONCAT(COLUMN_NAME ORDER BY SEQ_IN_INDEX SEPARATOR ', ')
		FROM information_schema.STATISTICS
		WHERE TABLE_SCHEMA = \(Self.schemaSQL(table)) AND TABLE_NAME = \(Self.literal(table.name))
		GROUP BY INDEX_NAME, NON_UNIQUE ORDER BY INDEX_NAME <> 'PRIMARY', INDEX_NAME
		"""
		return try await queue.perform {
			try await self.read(sql).map { row in
				let unique = Self.string(row[1]) == "0"
				let columns = Self.string(row[2])
				return SchemaObject(name: Self.string(row[0]), detail: (unique ? "UNIQUE  " : "") + columns)
			}
		}
	}

	public func foreignKeys(of table: SchemaTable) async throws -> [SchemaObject] {
		let sql = """
		SELECT CONSTRAINT_NAME, GROUP_CONCAT(COLUMN_NAME ORDER BY ORDINAL_POSITION SEPARATOR ', '),
			REFERENCED_TABLE_SCHEMA, REFERENCED_TABLE_NAME,
			GROUP_CONCAT(REFERENCED_COLUMN_NAME ORDER BY ORDINAL_POSITION SEPARATOR ', ')
		FROM information_schema.KEY_COLUMN_USAGE
		WHERE TABLE_SCHEMA = \(Self.schemaSQL(table)) AND TABLE_NAME = \(Self.literal(table.name))
			AND REFERENCED_TABLE_NAME IS NOT NULL
		GROUP BY CONSTRAINT_NAME, REFERENCED_TABLE_SCHEMA, REFERENCED_TABLE_NAME ORDER BY CONSTRAINT_NAME
		"""
		return try await queue.perform {
			try await self.read(sql).map { row in
				let target = (row[2] == .null || row[2] == .text(table.schema ?? "") ? "" : Self.string(row[2]) + ".")
					+ Self.string(row[3])
				return SchemaObject(name: Self.string(row[0]),
				                    detail: Self.string(row[1]) + " → " + target + " (" + Self.string(row[4]) + ")",
				                    columns: Self.string(row[1]).components(separatedBy: ", "))
			}
		}
	}

	public func triggers(of table: SchemaTable) async throws -> [SchemaObject] {
		let sql = """
		SELECT TRIGGER_NAME, ACTION_TIMING, EVENT_MANIPULATION FROM information_schema.TRIGGERS
		WHERE EVENT_OBJECT_SCHEMA = \(Self.schemaSQL(table)) AND EVENT_OBJECT_TABLE = \(Self.literal(table.name))
		ORDER BY TRIGGER_NAME
		"""
		return try await queue.perform {
			try await self.read(sql).map { row in
				SchemaObject(name: Self.string(row[0]), detail: Self.string(row[1]) + " " + Self.string(row[2]))
			}
		}
	}

	public func structures() async throws -> [TableStructure] {
		let tables = try await tables()
		return try await queue.perform {
			// The database is named only when tables of several are listed.
			let schema = "IF(DATABASE() IS NULL, TABLE_SCHEMA, NULL)"
			let own = "IF(DATABASE() IS NULL, TABLE_SCHEMA NOT IN \(Self.systemSchemas), TABLE_SCHEMA = DATABASE())"
			func name(_ schema: DatabaseValue, _ table: DatabaseValue) -> String {
				SchemaTable(name: Self.string(table), schema: schema == .null ? nil : Self.string(schema)).displayName
			}
			let columns = try await self.read("""
			SELECT \(schema), TABLE_NAME, COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, COLUMN_KEY FROM information_schema.COLUMNS
			WHERE \(own) ORDER BY TABLE_SCHEMA, TABLE_NAME, ORDINAL_POSITION
			""").map { row in
				(name(row[0], row[1]), SchemaColumn(name: Self.string(row[2]), type: Self.string(row[3]),
				                                    notNull: Self.string(row[4]) == "NO", primaryKey: Self.string(row[5]) == "PRI"))
			}
			let keys = try await self.read("""
			SELECT \(schema), TABLE_NAME, CONSTRAINT_NAME, COLUMN_NAME,
				IF(REFERENCED_TABLE_SCHEMA = DATABASE(), NULL, REFERENCED_TABLE_SCHEMA), REFERENCED_TABLE_NAME, REFERENCED_COLUMN_NAME
			FROM information_schema.KEY_COLUMN_USAGE WHERE \(own) AND REFERENCED_TABLE_NAME IS NOT NULL
			ORDER BY TABLE_SCHEMA, TABLE_NAME, CONSTRAINT_NAME, ORDINAL_POSITION
			""").map { row in
				(name(row[0], row[1]), Self.string(row[2]), Self.string(row[3]), name(row[4], row[5]), Self.string(row[6]))
			}
			let indexes = try await self.read("""
			SELECT \(schema), TABLE_NAME, INDEX_NAME, NON_UNIQUE, INDEX_TYPE, COLUMN_NAME FROM information_schema.STATISTICS
			WHERE \(own) AND INDEX_NAME <> 'PRIMARY' ORDER BY TABLE_SCHEMA, TABLE_NAME, INDEX_NAME, SEQ_IN_INDEX
			""").map { row -> (String, String, TableStructure.Index.Kind, String?) in
				let kind = TableStructure.Index.Kind(rawValue: Self.string(row[4])) ?? (Self.string(row[3]) == "0" ? .unique : .plain)
				return (name(row[0], row[1]), Self.string(row[2]), kind, row[5] == .null ? nil : Self.string(row[5]))
			}
			let version = try await self.read("SELECT VERSION()").first.map { Self.string($0[0]) } ?? ""
			let defaults = try await self.read("""
			SELECT \(schema), TABLE_NAME, COLUMN_NAME, COLUMN_DEFAULT, EXTRA, DATA_TYPE FROM information_schema.COLUMNS
			WHERE \(own) AND COLUMN_DEFAULT IS NOT NULL
			""").map { row in
				(name(row[0], row[1]), Self.string(row[2]), Self.defaultSQL(Self.string(row[3]), extra: Self.string(row[4]), type: Self.string(row[5]), version: version))
			}
			return TableStructure.assemble(tables, columns: columns, keys: keys, indexes: indexes, defaults: defaults)
		}
	}

	/// A default value in SQL. MariaDB tells it so from 10.2.7 on, other servers give a text without its quotes.
	static func defaultSQL(_ value: String, extra: String, type: String, version: String) -> String {
		let isSQL = version.contains("MariaDB") && version.compare("10.2.7", options: .numeric) != .orderedAscending
		let isTime = ["datetime", "timestamp"].contains(type.lowercased()) && value.uppercased().hasPrefix("CURRENT_TIMESTAMP")
		if isSQL || isTime || extra.contains("DEFAULT_GENERATED") || type.lowercased() == "bit" { return value }
		return literal(value)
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

	/// Counts from the server are added without trapping on overflow.
	static func added(_ a: Int, _ b: Int) -> Int {
		let (sum, overflow) = a.addingReportingOverflow(b)
		return overflow ? .max : sum
	}
}
