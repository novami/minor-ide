/// What the pointer over a table or column shows.
nonisolated enum SchemaDescription {
	/// Lines of a table shown, one may have hundreds of columns.
	static let maxColumns = 30

	/// `author_id int NOT NULL`, the table and what the column refers to.
	static func column(_ column: SchemaColumn, of table: String, target: String?) -> [MarkupBlock] {
		[.code(line(column), language: "sql"), .plain(table + (target.map { " → " + $0 } ?? ""))]
	}

	/// The name and the columns, one on a line.
	static func table(_ name: String, _ columns: [SchemaColumn]) -> [MarkupBlock] {
		guard !columns.isEmpty else { return [.plain(name)] }
		let lines = columns.prefix(maxColumns).map(line) + (columns.count > maxColumns ? ["…"] : [])
		return [.plain(name), .code(lines.joined(separator: "\n"), language: "sql")]
	}

	private static func line(_ column: SchemaColumn) -> String {
		var line = column.name
		if !column.type.isEmpty { line += " " + column.type }
		if column.notNull { line += " NOT NULL" }
		if column.primaryKey { line += " PRIMARY KEY" }
		return line
	}
}
