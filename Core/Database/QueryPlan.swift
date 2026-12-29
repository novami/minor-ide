import Foundation

/// How a server means to run a statement, read from its own `EXPLAIN`. The statement does not run.
nonisolated struct QueryPlan: Sendable, Equatable {
	enum Access: Sendable, Equatable {
		case wholeTable, wholeIndex, range, lookup, single
		/// Any other step, in the words of the server.
		case other(String)
	}

	struct Step: Sendable, Equatable {
		var depth = 0
		var access: Access
		var table = ""
		/// What the statement calls the table, when that is another name.
		var alias = ""
		var index = ""
		/// An estimate, nil when the server gives none.
		var rows: Int?
		var note = ""
		/// A table read whole that may be large.
		var isCostly = false
	}

	/// A table with fewer rows is read whole on purpose, an index would not be faster.
	static let manyRows = 1000
	/// What PostgreSQL counts for reading about as many rows.
	private static let manyCost = 25.0
	private static let explained: Set<String> = ["select", "with", "insert", "update", "delete", "replace", "table", "values"]

	var steps: [Step] = []

	/// Tables read whole that may be large, each once.
	var costlyTables: [String] {
		steps.reduce(into: []) { if $1.isCostly, !$0.contains($1.table) { $0.append($1.table) } }
	}

	/// The statement that asks for the plan of `sql`, nil unless that is a single one that reads or changes rows.
	static func question(for sql: String, dialect: SQLStatements.Dialect) -> String? {
		let ranges = SQLStatements.ranges(in: sql, dialect: dialect)
		guard ranges.count == 1, explained.contains(SQLStatements.keyword(of: sql)) else { return nil }
		switch dialect {
		// The form with a row for each table, whatever the server is set to.
		case .mysql: return "EXPLAIN FORMAT=TRADITIONAL " + sql
		case .postgresql: return "EXPLAIN " + sql
		case .sqlite: return "EXPLAIN QUERY PLAN " + sql
		case .redis: return nil
		}
	}

	/// `sql` is the statement, which tells the tables behind the short names in an answer.
	init(_ result: QueryResult, of sql: String = "", dialect: SQLStatements.Dialect) {
		switch dialect {
		case .mysql: steps = Self.mysql(result)
		case .postgresql: steps = Self.postgres(result.rows.compactMap { $0.first.map(Self.text) })
		case .sqlite: steps = Self.sqlite(result)
		case .redis: break
		}
		let references = SQLCompletion.tokenize(Array(sql.utf8), caret: -1, mysql: dialect == .mysql).map(SQLCompletion.references) ?? []
		for at in steps.indices {
			let names = Set(references.filter { $0.alias?.caseInsensitiveCompare(steps[at].table) == .orderedSame }.map(\.name))
			// Parts of a statement may give one short name to more tables.
			if names.count == 1, let name = names.first, name != steps[at].table { (steps[at].table, steps[at].alias) = (name, steps[at].table) }
		}
	}

	private static func text(_ value: DatabaseValue) -> String {
		switch value {
		case .text(let text): text
		case .integer(let number): String(number)
		case .real(let number): String(number)
		case .null, .blob: ""
		}
	}

	// MARK: MySQL and MariaDB

	private static func mysql(_ result: QueryResult) -> [Step] {
		let places = Dictionary(result.columns.enumerated().map { ($1.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
		return result.rows.map { row in
			func value(_ name: String) -> String { places[name].flatMap { row.indices.contains($0) ? text(row[$0]) : nil } ?? "" }
			let kind = value("type").lowercased(), extra = value("extra"), select = value("select_type"), table = value("table")
			let access: Access = switch kind {
			case "all": .wholeTable
			// The rows are in the primary key itself, so it is the whole table unless the index alone is enough.
			case "index": extra.contains("Using index") ? .wholeIndex : .wholeTable
			case "range", "index_merge": .range
			case "ref", "ref_or_null", "fulltext", "index_subquery", "unique_subquery", "eq_ref": .lookup
			case "const", "system": .single
			default: .other(kind.isEmpty ? extra : kind)
			}
			let rows = Int(value("rows"))
			let notes = [["SIMPLE", "PRIMARY"].contains(select) ? "" : select, access == .other(extra) ? "" : extra].filter { !$0.isEmpty }
			// `<derived2>` holds the rows of another step.
			return Step(access: access, table: table, index: value("key"), rows: rows, note: notes.joined(separator: " · "),
			            isCostly: access == .wholeTable && !table.hasPrefix("<") && (rows ?? manyRows) >= manyRows)
		}
	}

	// MARK: PostgreSQL

	private static func postgres(_ lines: [String]) -> [Step] {
		var steps: [Step] = [], indents: [Int] = []
		for line in lines {
			var rest = line.drop { $0 == " " }
			var indent = line.count - rest.count
			if rest.hasPrefix("->") {
				rest = rest.dropFirst(2).drop { $0 == " " }
				indent = line.count - rest.count
			}
			guard let cost = rest.range(of: "  (cost=") else {
				// A condition, a sort key and others belong to the step above. What stands apart, as `JIT:`, does not.
				if indent > 0, !steps.isEmpty, !rest.isEmpty {
					let note = steps[steps.count - 1].note
					steps[steps.count - 1].note = note.isEmpty ? String(rest) : note + " · " + rest
				}
				continue
			}
			while let last = indents.last, last >= indent { indents.removeLast() }
			var step = step(String(rest[..<cost.lowerBound]), cost: rest[cost.upperBound...])
			step.depth = indents.count
			indents.append(indent)
			steps.append(step)
		}
		return steps
	}

	/// `Parallel Seq Scan on public.orders o`, `Index Scan using orders_pkey on orders`
	private static func step(_ name: String, cost: Substring) -> Step {
		let numbers = cost.prefix { $0 != ")" }.split(separator: " ")
		// `0.00..35.50`
		let total = numbers.first.flatMap { range in range.range(of: "..").flatMap { Double(range[$0.upperBound...]) } }
		let rows = numbers.first { $0.hasPrefix("rows=") }.flatMap { Int($0.dropFirst(5)) }
		var words = name, index = "", table = ""
		if let on = words.range(of: " on ") {
			table = word(words[on.upperBound...])
			words = String(words[..<on.lowerBound])
		}
		if let using = words.range(of: " using ") {
			index = word(words[using.upperBound...])
			words = String(words[..<using.lowerBound])
		}
		if words.hasSuffix("Bitmap Index Scan") { (index, table) = (table, "") }
		let access: Access = switch words.replacingOccurrences(of: "Parallel ", with: "") {
		case "Seq Scan": .wholeTable
		case "Index Scan", "Index Only Scan", "Index Scan Backward", "Index Only Scan Backward", "Bitmap Index Scan": .lookup
		default: .other(words)
		}
		return Step(access: access, table: table, index: index, rows: rows, isCostly: access == .wholeTable && (total ?? manyCost) >= manyCost)
	}

	/// The first name, which may stand in quotes.
	private static func word(_ text: Substring) -> String {
		var isQuoted = false
		return String(text.prefix { character in
			if character == "\"" { isQuoted.toggle() }
			return isQuoted || character != " "
		}).replacingOccurrences(of: "\"", with: "")
	}

	// MARK: SQLite

	private static func sqlite(_ result: QueryResult) -> [Step] {
		var depths: [String: Int] = [:]
		return result.rows.compactMap { row in
			guard row.count >= 4 else { return nil }
			let depth = depths[text(row[1])].map { $0 + 1 } ?? 0
			depths[text(row[0])] = depth
			var step = sqliteStep(text(row[3]))
			step.depth = depth
			return step
		}
	}

	/// `SCAN orders`, `SCAN TABLE orders AS o`, `SEARCH o USING INDEX by_user (user_id=?)`
	private static func sqliteStep(_ detail: String) -> Step {
		let isScan = detail.hasPrefix("SCAN "), isSearch = detail.hasPrefix("SEARCH ")
		guard isScan || isSearch, detail != "SCAN CONSTANT ROW", !detail.contains("SUBQUERY"), !detail.contains(" VIRTUAL TABLE ") else { return Step(access: .other(detail)) }
		var rest = detail.dropFirst(isScan ? 5 : 7)
		if rest.hasPrefix("TABLE ") { rest = rest.dropFirst(6) }
		let table = rest.range(of: " USING ").map { String(rest[..<$0.lowerBound]) } ?? String(rest)
		let using = rest.range(of: " USING ").map { rest[$0.upperBound...] } ?? ""
		let name = table.range(of: " AS ").map { String(table[..<$0.lowerBound]) } ?? table
		// Rows of a step above, as `(subquery-1)`.
		let isMade = table.hasPrefix("(")
		guard !using.isEmpty else { return Step(access: isScan ? .wholeTable : .lookup, table: name, isCostly: isScan && !isMade) }
		let condition = using.firstIndex(of: "(").map { String(using[$0...]) } ?? ""
		let words = using.prefix { $0 != "(" }.split(separator: " ")
		let isKey = using.hasPrefix("INTEGER PRIMARY KEY")
		let index = isKey ? "PRIMARY KEY" : words.last == "INDEX" ? "" : words.last.map(String.init) ?? ""
		// An index made only for this statement.
		let note = [using.hasPrefix("AUTOMATIC") ? words.joined(separator: " ") : "", condition].filter { !$0.isEmpty }.joined(separator: " ")
		let isRange = condition.contains("<") || condition.contains(">")
		return Step(access: isScan ? .wholeIndex : isRange ? .range : isKey ? .single : .lookup, table: name, index: index, note: note)
	}
}
