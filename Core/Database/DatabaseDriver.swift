import Foundation

/// Bounds of what a result keeps.
nonisolated public enum DatabaseLimits {
	/// Longer text is cut.
	public static let text = 10_000
	/// A result stops growing at this many bytes.
	public static let resultBytes = 64 << 20
	/// The most rows a table is read with.
	public static let tableRows = 10_000
}

/// One cell of a result.
/// Rows of the app's own schema queries, at least `width` values each: a server that answers
/// with fewer columns must not make the readers index past the end.
nonisolated func schemaRows(_ rows: [[DatabaseValue]], width: Int = 8) -> [[DatabaseValue]] {
	rows.map { $0.count >= width ? $0 : $0 + Array(repeating: .null, count: width - $0.count) }
}

nonisolated public enum DatabaseValue: Sendable, Equatable {
	case null
	case integer(Int64)
	case real(Double)
	/// Text, shortened by the driver when very long.
	case text(String)
	/// Binary data, only its size in bytes.
	case blob(Int)
}

nonisolated public struct QueryResult: Sendable, Equatable {
	/// Names of the result columns. Empty for statements without a result.
	public var columns: [String] = []
	public var rows: [[DatabaseValue]] = []
	/// More rows exist than were read.
	public var truncated = false
	/// Rows inserted, updated or deleted.
	public var changes = 0
	/// A transaction stays open after the statements.
	public var inTransaction = false
	/// A statement may have changed data or the schema.
	public var wrote = false
}

nonisolated public struct SchemaTable: Sendable, Equatable {
	public let name: String
	public let isView: Bool
	/// The database holding it, when tables of several are listed.
	public let schema: String?
	/// The type of a Redis key.
	public let detail: String
	/// How a command names a Redis key, whose bytes need not be text.
	public let reference: String?

	public init(name: String, isView: Bool = false, schema: String? = nil, detail: String = "", reference: String? = nil) {
		self.name = name
		self.isView = isView
		self.schema = schema
		self.detail = detail
		self.reference = reference
	}

	public var displayName: String { schema.map { $0 + "." + name } ?? name }
}

nonisolated public struct SchemaColumn: Sendable, Equatable {
	public let name: String
	/// As declared. May be empty.
	public let type: String
	public let notNull: Bool
	public let primaryKey: Bool
}

/// An index, foreign key or trigger of a table: its name and a short description (columns, target, event).
nonisolated public struct SchemaObject: Sendable, Equatable {
	public let name: String
	public let detail: String
	/// The columns of a foreign key in its own table.
	public let columns: [String]

	public init(name: String, detail: String, columns: [String] = []) {
		self.name = name
		self.detail = detail
		self.columns = columns
	}

	/// The columns in the first parentheses of "FOREIGN KEY (a, "B") REFERENCES …".
	public static func keyColumns(in definition: String) -> [String] {
		guard let open = definition.firstIndex(of: "("), let close = definition[open...].firstIndex(of: ")") else { return [] }
		return definition[definition.index(after: open)..<close].split(separator: ",").map {
			$0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
		}
	}

	/// "BEFORE INSERT OR UPDATE" and the like from the SQL of a trigger, read up to its `ON table`.
	public static func triggerEvent(in definition: String) -> String {
		let upper = definition.uppercased()
		let header = upper.range(of: " ON ").map { String(upper[..<$0.lowerBound]) } ?? upper
		guard let timing = ["BEFORE", "AFTER", "INSTEAD OF"].first(where: { header.contains(" \($0) ") }) else { return "" }
		let events = ["INSERT", "UPDATE", "DELETE", "TRUNCATE"].filter { header.contains(" \($0)") }
		return timing + " " + events.joined(separator: " OR ")
	}
}

nonisolated public struct DatabaseError: LocalizedError, Equatable {
	public let message: String

	public init(_ message: String) { self.message = message }

	public var errorDescription: String? { message }
}

/// An open connection. Calls run one after another off the main thread.
nonisolated public protocol DatabaseSession: AnyObject, Sendable {
	/// Whether statements may change data.
	var isWritable: Bool { get }
	/// False once closed or the connection was lost.
	var isOpen: Bool { get }
	func tables() async throws -> [SchemaTable]
	func columns(of table: SchemaTable) async throws -> [SchemaColumn]
	func indexes(of table: SchemaTable) async throws -> [SchemaObject]
	func foreignKeys(of table: SchemaTable) async throws -> [SchemaObject]
	func triggers(of table: SchemaTable) async throws -> [SchemaObject]
	/// All tables but views with their columns and foreign keys, read at once.
	func structures() async throws -> [TableStructure]
	/// Runs one or more statements. The rows are those of the last one returning any, at most
	/// `limit`. Throws `CancellationError` after `cancel()`.
	func run(_ sql: String, limit: Int) async throws -> QueryResult
	/// Interrupts the running `run`.
	func cancel()
	/// A statement reading a whole table.
	func selectAll(from table: SchemaTable) -> String
	func close()
}
