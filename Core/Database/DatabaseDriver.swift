import Foundation

/// One cell of a result.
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
	/// Names of the result columns; empty for statements without a result.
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
}

nonisolated public struct SchemaColumn: Sendable, Equatable {
	public let name: String
	/// As declared; may be empty.
	public let type: String
	public let notNull: Bool
	public let primaryKey: Bool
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
	func tables() async throws -> [SchemaTable]
	func columns(of table: String) async throws -> [SchemaColumn]
	/// Runs one or more statements; the rows are those of the last one returning any, at most
	/// `limit`. Throws `CancellationError` after `cancel()`.
	func run(_ sql: String, limit: Int) async throws -> QueryResult
	/// Interrupts the running `run`.
	func cancel()
	/// A statement reading a whole table.
	func selectAll(from table: String) -> String
	func close()
}
