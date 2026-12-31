import Foundation
import os

/// A connection to a PostgreSQL server (10 or newer). In a read-only session every statement
/// runs in a read-only transaction of its own, which it cannot turn into a writing one. The
/// privileges of the database user remain the real boundary.
nonisolated public final class PostgresSession: DatabaseSession {
	/// What `cancel` needs to name this connection.
	private struct Backend: Sendable {
		var processID: UInt32 = 0
		var key: [UInt8] = []
	}

	public let isWritable: Bool
	private let transport: PostgresTransport
	private let queue: SessionQueue
	/// The last `ReadyForQuery` reported an open transaction.
	private let transaction = OSAllocatedUnfairLock(initialState: false)

	private init(options: ServerOptions, transport: PostgresTransport, backend: Backend, writable: Bool) {
		self.transport = transport
		queue = SessionQueue(
			interrupt: { try await Self.cancel(backend, options) },
			drop: { transport.cancel() },
			quit: { transport.quit() })
		isWritable = writable
	}

	public var isOpen: Bool { queue.isOpen }

	/// Whether the connection is encrypted.
	var isEncrypted: Bool { transport.isEncrypted }

	public func cancel() { queue.cancel() }

	public func close() { queue.close() }

	// MARK: Connecting

	public static func open(_ options: ServerOptions, writable: Bool) async throws -> PostgresSession {
		var options = options
		if options.user.isEmpty { options.user = NSUserName() }
		do {
			let transport = try await PostgresTransport.connect(options)
			do {
				let backend = try await transport.withDeadline { try await signIn(transport, options) }
				return PostgresSession(options: options, transport: transport, backend: backend, writable: writable)
			} catch {
				transport.cancel()
				try Task.checkCancellation()
				throw error
			}
		} catch {
			throw SessionQueue.readable(error)
		}
	}

	private static func signIn(_ transport: PostgresTransport, _ options: ServerOptions) async throws -> Backend {
		try await transport.write(PostgresProtocol.startup(user: options.user, database: options.database))
		var backend = Backend()
		var scram: PostgresSCRAM?
		// A started exchange has to end with the proof of the server.
		var proven = true
		var accepted = false
		while true {
			let (type, payload) = try await transport.read(limit: PostgresTransport.signInLimit)
			var reader = PostgresProtocol.Reader(payload)
			switch type {
			case "R" where !accepted:
				switch try reader.int32() {
				case 0:
					guard proven else { throw DatabaseError(Strings.database.serverNotProven) }
					accepted = true
				case 10 where scram == nil:
					var mechanisms: [String] = []
					while reader.remaining > 1 { mechanisms.append(try reader.string()) }
					guard mechanisms.contains(PostgresSCRAM.mechanism) else {
						throw DatabaseError(Strings.database.unsupportedAuthentication(plugin: mechanisms.joined(separator: ", ")))
					}
					guard !options.password.isEmpty else { throw DatabaseError(Strings.database.passwordRequired) }
					let exchange = PostgresSCRAM(password: options.password)
					scram = exchange
					proven = false
					try await transport.write(PostgresProtocol.saslInitial(
						mechanism: PostgresSCRAM.mechanism, data: Array(exchange.clientFirst.utf8)))
				case 11:
					guard var exchange = scram, exchange.serverSignature == nil else { throw ProtocolViolation() }
					let answer = try exchange.clientFinal(serverFirst: String(decoding: reader.rest(), as: UTF8.self))
					scram = exchange
					try await transport.write(PostgresProtocol.message("p", Array(answer.utf8)))
				case 12:
					guard scram?.verifies(serverFinal: String(decoding: reader.rest(), as: UTF8.self)) == true else {
						throw DatabaseError(Strings.database.serverNotProven)
					}
					proven = true
				case let method:
					let name = [3: "password", 5: "md5", 7: "gss", 9: "sspi"][method] ?? String(method)
					throw DatabaseError(Strings.database.unsupportedAuthentication(plugin: name))
				}
			case "K" where accepted:
				backend.processID = try reader.uint32()
				backend.key = Array(reader.rest())
			case "S", "N":
				continue
			case "Z" where accepted:
				return backend
			case "E":
				throw try PostgresProtocol.ServerError(payload)
			default:
				throw ProtocolViolation()
			}
		}
	}

	/// Asks the server over a new connection to stop the statement of `backend`.
	private static func cancel(_ backend: Backend, _ options: ServerOptions) async throws {
		let side = try await PostgresTransport.connect(options)
		defer { side.cancel() }
		try await side.write(PostgresProtocol.cancelRequest(processID: backend.processID, key: backend.key))
		// The server has passed the request on once it closes.
		await side.waitForClose()
	}

	// MARK: Statements

	/// Runs one statement and reads everything up to `ReadyForQuery`.
	@discardableResult
	private func execute(_ sql: String, parameters: [String] = [], limit: Int = 0) async throws -> QueryResult {
		try await transport.write(PostgresProtocol.query(sql, parameters: parameters))
		var result = QueryResult()
		var columns: [PostgresProtocol.Column] = []
		var bytes = 0
		var failure: PostgresProtocol.ServerError?
		var copied = false
		while true {
			let (type, payload) = try await transport.read()
			switch type {
			case "T":
				columns = try PostgresProtocol.Column.list(payload)
				result.columns = columns.map(\.name)
			case "D":
				// Rows past the limit are read and dropped, so the connection stays usable.
				if result.rows.count < limit && bytes < DatabaseLimits.resultBytes {
					result.rows.append(try PostgresProtocol.row(payload, columns: columns, size: &bytes))
				} else {
					result.truncated = true
				}
			case "C":
				var reader = PostgresProtocol.Reader(payload)
				let effect = PostgresProtocol.effect(tag: try reader.string(), hasColumns: !columns.isEmpty)
				result.changes = effect.changes
				result.wrote = effect.wrote
			case "E":
				let error = try PostgresProtocol.ServerError(payload)
				// The server closes without another message.
				if error.isFatal { throw error }
				failure = error
			// The server waits for data. It skipped the `Sync` already sent.
			case "G":
				copied = true
				try await transport.write(PostgresProtocol.message("f", [0]) + PostgresProtocol.message("S"))
			case "H":
				copied = true
			case "Z":
				transaction.withLock { $0 = payload.first != UInt8(ascii: "I") }
				if copied { throw DatabaseError(Strings.database.copyNotSupported) }
				if let failure { throw failure }
				return result
			// Parsed, bound, no rows, empty statement, notices, settings and notifications.
			case "1", "2", "n", "I", "N", "S", "A", "d", "c":
				continue
			default:
				throw ProtocolViolation()
			}
		}
	}

	/// Ends a transaction a stopped statement of a read-only session may have left.
	private func leaveTransaction() async throws {
		if !isWritable && transaction.withLock({ $0 }) { try await execute("ROLLBACK") }
	}

	private func readOnly(_ sql: String, limit: Int) async throws -> QueryResult {
		try await leaveTransaction()
		try await execute("BEGIN READ ONLY")
		do {
			// After the first query the transaction can no longer be made a writing one, and
			// inside it neither `DO` nor a procedure can commit.
			try await execute("SELECT 1")
			var result = try await execute(sql, limit: limit)
			// Keeps what `SET` changed. Nothing else can have been written.
			try await execute("COMMIT")
			result.wrote = false
			result.changes = 0
			return result
		} catch {
			_ = try? await execute("ROLLBACK")
			throw error
		}
	}

	public func run(_ sql: String, limit: Int) async throws -> QueryResult {
		let hasNUL = sql.utf8.contains(0)
		let statements = SQLStatements.postgresTexts(in: sql)
		return try await queue.perform(since: queue.generation) {
			var result = QueryResult()
			guard !hasNUL else { throw DatabaseError(Strings.database.nulCharacter) }
			for statement in statements {
				guard !self.queue.isCancelled else { throw CancellationError() }
				let single = try await self.isWritable
					? self.execute(statement, limit: limit)
					: self.readOnly(statement, limit: limit)
				if !single.columns.isEmpty {
					result.columns = single.columns
					result.rows = single.rows
					result.truncated = single.truncated
				}
				result.changes += single.changes
				result.wrote = result.wrote || single.wrote
				result.inTransaction = self.transaction.withLock { $0 }
			}
			return result
		}
	}

	// MARK: Schema

	/// Tables of the connected database but the server's own. Those outside `public` carry
	/// their schema.
	public func tables() async throws -> [SchemaTable] {
		try await queue.perform {
			try await self.leaveTransaction()
			let sql = """
			SELECT n.nspname, c.relname, c.relkind IN ('v', 'm')
			FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
			WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f') AND n.nspname <> 'information_schema' AND n.nspname !~ '^pg_'
			ORDER BY n.nspname <> 'public', n.nspname, c.relkind IN ('v', 'm'), c.relname
			"""
			return try await schemaRows(self.execute(sql, limit: .max).rows).map { row in
				let schema = Self.string(row[0])
				return SchemaTable(name: Self.string(row[1]), isView: Self.string(row[2]) == "t",
				                   schema: schema == "public" ? nil : schema)
			}
		}
	}

	public func columns(of table: SchemaTable) async throws -> [SchemaColumn] {
		try await queue.perform {
			try await self.leaveTransaction()
			let sql = """
			SELECT a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod), a.attnotnull,
				EXISTS (SELECT 1 FROM pg_catalog.pg_index i
					WHERE i.indrelid = c.oid AND i.indisprimary AND a.attnum = ANY (i.indkey))
			FROM pg_catalog.pg_attribute a
			JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
			JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
			WHERE n.nspname = $1 AND c.relname = $2 AND a.attnum > 0 AND NOT a.attisdropped
			ORDER BY a.attnum
			"""
			let rows = try await schemaRows(self.execute(sql, parameters: [table.schema ?? "public", table.name], limit: .max).rows)
			return rows.map { row in
				SchemaColumn(name: Self.string(row[0]), type: Self.string(row[1]),
				             notNull: Self.string(row[2]) == "t", primaryKey: Self.string(row[3]) == "t")
			}
		}
	}

	public func indexes(of table: SchemaTable) async throws -> [SchemaObject] {
		try await catalog("""
			SELECT i.relname, ix.indisunique, ix.indisprimary,
				(SELECT string_agg(pg_catalog.pg_get_indexdef(ix.indexrelid, k, true), ', ' ORDER BY k)
				 FROM generate_series(1, ix.indnkeyatts::int) k)
			FROM pg_catalog.pg_index ix
			JOIN pg_catalog.pg_class t ON t.oid = ix.indrelid
			JOIN pg_catalog.pg_class i ON i.oid = ix.indexrelid
			JOIN pg_catalog.pg_namespace n ON n.oid = t.relnamespace
			WHERE n.nspname = $1 AND t.relname = $2 ORDER BY NOT ix.indisprimary, i.relname
			""", table) { row in
			var parts: [String] = []
			if Self.string(row[2]) == "t" { parts.append("PRIMARY KEY") } else if Self.string(row[1]) == "t" { parts.append("UNIQUE") }
			parts.append(Self.string(row[3]))
			return SchemaObject(name: Self.string(row[0]), detail: parts.joined(separator: "  "))
		}
	}

	public func foreignKeys(of table: SchemaTable) async throws -> [SchemaObject] {
		try await catalog("""
			SELECT c.conname, pg_catalog.pg_get_constraintdef(c.oid)
			FROM pg_catalog.pg_constraint c
			JOIN pg_catalog.pg_class t ON t.oid = c.conrelid
			JOIN pg_catalog.pg_namespace n ON n.oid = t.relnamespace
			WHERE c.contype = 'f' AND n.nspname = $1 AND t.relname = $2 ORDER BY c.conname
			""", table) { row in
			let definition = Self.string(row[1]).replacingOccurrences(of: "FOREIGN KEY ", with: "")
				.replacingOccurrences(of: " REFERENCES ", with: " → ")
			return SchemaObject(name: Self.string(row[0]), detail: definition,
			                    columns: SchemaObject.keyColumns(in: Self.string(row[1])))
		}
	}

	public func triggers(of table: SchemaTable) async throws -> [SchemaObject] {
		try await catalog("""
			SELECT g.tgname, pg_catalog.pg_get_triggerdef(g.oid)
			FROM pg_catalog.pg_trigger g
			JOIN pg_catalog.pg_class t ON t.oid = g.tgrelid
			JOIN pg_catalog.pg_namespace n ON n.oid = t.relnamespace
			WHERE NOT g.tgisinternal AND n.nspname = $1 AND t.relname = $2 ORDER BY g.tgname
			""", table) { row in
			SchemaObject(name: Self.string(row[0]), detail: SchemaObject.triggerEvent(in: Self.string(row[1])))
		}
	}

	public func structures() async throws -> [TableStructure] {
		let tables = try await tables()
		return try await queue.perform {
			try await self.leaveTransaction()
			func name(_ schema: DatabaseValue, _ table: DatabaseValue) -> String {
				SchemaTable(name: Self.string(table), schema: Self.string(schema) == "public" ? nil : Self.string(schema)).displayName
			}
			let own = "n.nspname <> 'information_schema' AND n.nspname !~ '^pg_'"
			let columns = try await schemaRows(self.execute("""
			SELECT n.nspname, c.relname, a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod), a.attnotnull,
				EXISTS (SELECT 1 FROM pg_catalog.pg_index i
					WHERE i.indrelid = c.oid AND i.indisprimary AND a.attnum = ANY (i.indkey))
			FROM pg_catalog.pg_attribute a
			JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
			JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
			WHERE c.relkind IN ('r', 'p', 'f') AND \(own) AND a.attnum > 0 AND NOT a.attisdropped
			ORDER BY n.nspname, c.relname, a.attnum
			""", limit: .max).rows).map { row in
				(name(row[0], row[1]), SchemaColumn(name: Self.string(row[2]), type: Self.string(row[3]),
				                                    notNull: Self.string(row[4]) == "t", primaryKey: Self.string(row[5]) == "t"))
			}
			let keys = try await schemaRows(self.execute("""
			SELECT n.nspname, t.relname, c.conname, a.attname, fn.nspname, ft.relname, fa.attname
			FROM pg_catalog.pg_constraint c
			CROSS JOIN LATERAL generate_subscripts(c.conkey, 1) AS k(nr)
			JOIN pg_catalog.pg_class t ON t.oid = c.conrelid
			JOIN pg_catalog.pg_namespace n ON n.oid = t.relnamespace
			JOIN pg_catalog.pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = c.conkey[k.nr]
			JOIN pg_catalog.pg_class ft ON ft.oid = c.confrelid
			JOIN pg_catalog.pg_namespace fn ON fn.oid = ft.relnamespace
			JOIN pg_catalog.pg_attribute fa ON fa.attrelid = c.confrelid AND fa.attnum = c.confkey[k.nr]
			WHERE c.contype = 'f' AND \(own) ORDER BY n.nspname, t.relname, c.conname, k.nr
			""", limit: .max).rows).map { row in
				(name(row[0], row[1]), Self.string(row[2]), Self.string(row[3]), name(row[4], row[5]), Self.string(row[6]))
			}
			let indexes = try await schemaRows(self.execute("""
			SELECT n.nspname, t.relname, i.relname, ix.indisunique, a.attname
			FROM pg_catalog.pg_index ix
			CROSS JOIN LATERAL generate_series(0, ix.indnkeyatts::int - 1) AS k(nr)
			JOIN pg_catalog.pg_class t ON t.oid = ix.indrelid
			JOIN pg_catalog.pg_class i ON i.oid = ix.indexrelid
			JOIN pg_catalog.pg_namespace n ON n.oid = t.relnamespace
			LEFT JOIN pg_catalog.pg_attribute a ON a.attrelid = t.oid AND a.attnum = ix.indkey[k.nr] AND a.attnum > 0
			WHERE t.relkind IN ('r', 'p') AND NOT ix.indisprimary AND NOT ix.indisexclusion AND \(own)
			ORDER BY n.nspname, t.relname, i.relname, k.nr
			""", limit: .max).rows).map { row -> (String, String, TableStructure.Index.Kind, String?) in
				(name(row[0], row[1]), Self.string(row[2]), Self.string(row[3]) == "t" ? .unique : .plain, row[4] == .null ? nil : Self.string(row[4]))
			}
			// The expression of a generated column is kept as a default value. Older servers do not have such columns.
			let defaults = try await schemaRows(self.execute("""
			SELECT n.nspname, c.relname, a.attname, pg_catalog.pg_get_expr(d.adbin, d.adrelid)
			FROM pg_catalog.pg_attrdef d
			JOIN pg_catalog.pg_attribute a ON a.attrelid = d.adrelid AND a.attnum = d.adnum
			JOIN pg_catalog.pg_class c ON c.oid = d.adrelid
			JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
			WHERE c.relkind IN ('r', 'p', 'f') AND \(own) AND COALESCE(to_jsonb(a) ->> 'attgenerated', '') = ''
			""", limit: .max).rows).map { row in (name(row[0], row[1]), Self.string(row[2]), Self.string(row[3])) }
			return TableStructure.assemble(tables, columns: columns, keys: keys, indexes: indexes, defaults: defaults)
		}
	}

	private func catalog(_ sql: String, _ table: SchemaTable, _ map: @escaping @Sendable ([DatabaseValue]) -> SchemaObject)
		async throws -> [SchemaObject] {
		try await queue.perform {
			try await self.leaveTransaction()
			let rows = try await schemaRows(self.execute(sql, parameters: [table.schema ?? "public", table.name], limit: .max).rows)
			return rows.map(map)
		}
	}

	private static func string(_ value: DatabaseValue) -> String {
		if case .text(let text) = value { text } else { "" }
	}

	/// Limited just past the largest row limit, so the server does not send a whole large table.
	public func selectAll(from table: SchemaTable) -> String {
		let name = [table.schema ?? "public", table.name]
			.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
			.joined(separator: ".")
		return "SELECT * FROM \(name) LIMIT \(DatabaseLimits.tableRows + 1);"
	}
}
