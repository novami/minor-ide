import Foundation

/// A query result as CSV or JSON. Binary values hold only their size in a result, so they
/// are left empty (CSV) or null (JSON). Text a spreadsheet would run as a formula gets an apostrophe in CSV.
nonisolated public enum ResultExport {
	/// RFC 4180: a comma between cells, a field with a comma, quote or line break in quotes.
	public static func csv(_ result: QueryResult) -> String {
		func field(_ raw: String) -> String {
			let formula = raw.first.map { "=+-@\t\r".contains($0) } == true && Double(raw) == nil
			let text = formula ? "'" + raw : raw
			return text.contains(where: { ",\"\n\r".contains($0) }) ? "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : text
		}
		func cell(_ value: DatabaseValue) -> String {
			switch value {
			case .null, .blob: ""
			case .integer(let i): String(i)
			case .real(let d): String(d)
			case .text(let s): field(s)
			}
		}
		let lines = [result.columns.map(field)] + result.rows.map { $0.map(cell) }
		return lines.map { $0.joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
	}

	/// An array of objects, one per row, with the keys in column order.
	public static func json(_ result: QueryResult) -> String {
		func string(_ text: String) -> String {
			guard let data = try? JSONSerialization.data(withJSONObject: [text], options: [.withoutEscapingSlashes]),
			      let array = String(data: data, encoding: .utf8) else { return "null" }
			return String(array.dropFirst().dropLast())
		}
		func cell(_ value: DatabaseValue) -> String {
			switch value {
			case .null, .blob: "null"
			case .integer(let i): String(i)
			case .real(let d): d.isFinite ? String(d) : "null"
			case .text(let s): string(s)
			}
		}
		let keys = result.columns.map(string)
		let rows = result.rows.map { row in
			"\t{" + zip(keys, row).map { $0 + ": " + cell($1) }.joined(separator: ", ") + "}"
		}
		return rows.isEmpty ? "[]\n" : "[\n" + rows.joined(separator: ",\n") + "\n]\n"
	}
}
