import Foundation

/// Changes made in the grid of a table, by row of the result they were made in.
nonisolated public struct TableChanges: Equatable, Sendable {
	/// Row, then column: the new value, `.text` or `.null`.
	public var updates: [Int: [Int: DatabaseValue]] = [:]
	public var deletes: Set<Int> = []
	/// New rows with a value per column, nil for the default of the column.
	public var inserts: [[DatabaseValue?]] = []

	public init() {}

	public var count: Int { updates.values.reduce(0) { $0 + $1.count } + deletes.count + inserts.count }
	public var isEmpty: Bool { deletes.isEmpty && inserts.isEmpty && updates.values.allSatisfy(\.isEmpty) }
}

/// The statements that make changes of a grid, with values written as hexadecimal text
/// so no value can end up as part of the statement.
nonisolated public enum TableEdit {
	/// A column whose value cannot be written back.
	public struct Problem: Error, Equatable {
		public let column: String
	}

	public struct Statement: Equatable, Sendable {
		public let sql: String
		/// How many rows it may change. An update that sets what is there changes none in MySQL.
		public let expected: ClosedRange<Int>
	}

	/// Whether the grid can write back values of the columns: the names are those of the table
	/// and there is a primary key to find the rows by.
	public static func isEditable(result: [String], columns: [SchemaColumn]) -> Bool {
		result == columns.map(\.name) && columns.contains(where: \.primaryKey)
	}

	/// Whether a value shown in the grid is whole and can be edited or used to find its row.
	public static func isWhole(_ value: DatabaseValue) -> Bool {
		switch value {
		case .blob: false
		case .text(let text): text.utf8.count < DatabaseLimits.text
		default: true
		}
	}

	/// The statements in the order they run: updates, deletes, then inserts.
	public static func statements(for changes: TableChanges, table: SchemaTable, columns: [SchemaColumn],
	                              rows: [[DatabaseValue]], dialect: SQLStatements.Dialect) throws -> [Statement] {
		let name = tableName(table, dialect)
		let keys = columns.indices.filter { columns[$0].primaryKey }
		func location(_ row: Int) throws -> String {
			guard rows.indices.contains(row) else { throw Problem(column: "") }
			let parts = try keys.map { key -> String in
				guard isWhole(rows[row][key]), rows[row][key] != .null else { throw Problem(column: columns[key].name) }
				return identifier(columns[key].name, dialect) + " = " + (try literal(rows[row][key], columns[key], dialect))
			}
			return parts.joined(separator: " AND ")
		}
		var result: [Statement] = []
		for row in changes.updates.keys.sorted() {
			let cells = changes.updates[row] ?? [:]
			let assignments = try cells.keys.sorted().map { column -> String in
				guard columns.indices.contains(column), rows.indices.contains(row), isWhole(rows[row][column]) else {
					throw Problem(column: columns.indices.contains(column) ? columns[column].name : "")
				}
				return identifier(columns[column].name, dialect) + " = " + (try literal(cells[column] ?? .null, columns[column], dialect))
			}
			if assignments.isEmpty || changes.deletes.contains(row) { continue }
			result.append(Statement(sql: "UPDATE \(name) SET \(assignments.joined(separator: ", ")) WHERE \(try location(row));",
			                        expected: 0...1))
		}
		for row in changes.deletes.sorted() {
			result.append(Statement(sql: "DELETE FROM \(name) WHERE \(try location(row));", expected: 1...1))
		}
		for values in changes.inserts {
			let given = columns.indices.filter { $0 < values.count && values[$0] != nil }
			let sql: String
			if given.isEmpty {
				sql = dialect == .mysql ? "INSERT INTO \(name) () VALUES ();" : "INSERT INTO \(name) DEFAULT VALUES;"
			} else {
				let names = given.map { identifier(columns[$0].name, dialect) }.joined(separator: ", ")
				let literals = try given.map { try literal(values[$0] ?? .null, columns[$0], dialect) }.joined(separator: ", ")
				sql = "INSERT INTO \(name) (\(names)) VALUES (\(literals));"
			}
			result.append(Statement(sql: sql, expected: 1...1))
		}
		return result
	}

	/// Runs the statements in one transaction. Nothing stays changed when one fails or changes
	/// a number of rows other than expected.
	public static func apply(_ statements: [Statement], on session: any DatabaseSession) async throws {
		_ = try await session.run("BEGIN", limit: 1)
		do {
			for statement in statements {
				let done = try await session.run(statement.sql, limit: 1)
				guard statement.expected.contains(done.changes) else { throw DatabaseError(Strings.database.unexpectedChanges(count: done.changes, sql: statement.sql)) }
			}
			_ = try await session.run("COMMIT", limit: 1)
		} catch {
			_ = try? await session.run("ROLLBACK", limit: 1)
			throw error
		}
	}

	// MARK: Writing values

	static func identifier(_ name: String, _ dialect: SQLStatements.Dialect) -> String {
		let quote = dialect == .mysql ? "`" : "\""
		return quote + name.replacingOccurrences(of: quote, with: quote + quote) + quote
	}

	static func tableName(_ table: SchemaTable, _ dialect: SQLStatements.Dialect) -> String {
		let parts = dialect == .postgresql ? [table.schema ?? "public", table.name] : [table.schema, table.name].compactMap { $0 }
		return parts.map { identifier($0, dialect) }.joined(separator: ".")
	}

	static func literal(_ value: DatabaseValue, _ column: SchemaColumn, _ dialect: SQLStatements.Dialect) throws -> String {
		switch value {
		case .null: return "NULL"
		case .integer(let number): return String(number)
		case .real, .blob: throw Problem(column: column.name)
		case .text(let text):
			let hex = text.utf8.map { String(format: "%02X", $0) }.joined()
			switch dialect {
			case .redis: throw Problem(column: column.name)
			case .sqlite: return "CAST(X'\(hex)' AS TEXT)"
			case .mysql: return "CONVERT(X'\(hex)' USING utf8mb4)"
			case .postgresql:
				let decoded = "convert_from(decode('\(hex)', 'hex'), 'UTF8')"
				let type = column.type.lowercased()
				if ["text", "character", "varchar", "char", "citext", "name"].contains(where: type.hasPrefix) { return decoded }
				// The declared type comes from the server. It is only used when it is a plain name.
				guard !type.isEmpty, type.range(of: #"^[a-z_][a-z0-9_ ,()\[\]]*$"#, options: .regularExpression) != nil else {
					throw Problem(column: column.name)
				}
				return "CAST(\(decoded) AS \(type))"
			}
		}
	}
}
