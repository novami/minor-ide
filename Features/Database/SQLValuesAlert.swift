import AppKit

/// Asks what to put in place of the variables and placeholders of a statement written in PHP.
@MainActor
enum SQLValuesAlert {
	/// More would not fit in a dialog. The rest of a longer statement stays as it is written.
	private static let maxFields = 12
	/// What was entered last, by the name of the variable or the text before the placeholder.
	private static var entered: [String: String] = [:]

	/// Calls `run` with the statement ready to run. Without anything to fill in no dialog is shown.
	static func ask(for statement: PHPEmbeddedSQL, source: [UInt8], dialect: SQLStatements.Dialect, in window: NSWindow,
	                run: @escaping (String) -> Void) {
		let blanks = statement.blanks(in: source, dialect: dialect)
		guard !blanks.isEmpty else { return run(statement.filled([], with: [], dialect: dialect)) }
		let titles = blanks.enumerated().map { index, blank in title(of: blank, count: blanks[...index].count { $0.name == "?" }, in: statement) }
		// The same variable is asked for once.
		let names = titles.enumerated().filter { titles.firstIndex(of: $1) == $0 }.map(\.element)
		let (form, fields) = form(names.prefix(maxFields).map { ($0, entered[$0] ?? "") })
		let alert = NSAlert()
		alert.messageText = Strings.database.fillValues
		alert.informativeText = Strings.database.fillValuesInfo
		alert.accessoryView = form
		alert.addButton(withTitle: Strings.database.run)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = fields.first
		alert.beginSheetModal(for: window) { response in
			guard response == .alertFirstButtonReturn else { return }
			for (name, field) in zip(names, fields) { entered[name] = field.stringValue }
			run(statement.filled(blanks, with: titles.map { title in
				names.firstIndex(of: title).flatMap { fields.indices.contains($0) ? fields[$0].stringValue : nil } ?? ""
			}, dialect: dialect))
		}
	}

	/// `$id`, `:name`, or `email = ?` for a placeholder without a name.
	private static func title(of blank: PHPEmbeddedSQL.Blank, count: Int, in statement: PHPEmbeddedSQL) -> String {
		guard blank.name == "?" else { return String(blank.name.prefix(40)) }
		let before = statement.sql[..<blank.range.lowerBound].split { $0.isASCIISpace || $0 == PHPEmbeddedSQL.hole }.suffix(2)
		return before.map { String(decoding: $0, as: UTF8.self) }.joined(separator: " ").suffix(30) + " ? (\(count))"
	}

	static func form(_ rows: [(name: String, value: String)]) -> (view: NSView, fields: [NSTextField]) {
		let fields = rows.map { row in
			let field = NSTextField(string: row.value)
			field.setAccessibilityLabel(row.name)
			field.widthAnchor.constraint(equalToConstant: 340).isActive = true
			return field
		}
		let grid = NSGridView(views: zip(rows, fields).map { row, field in
			let label = NSTextField(labelWithString: row.name)
			label.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
			label.lineBreakMode = .byTruncatingHead
			return [label, field]
		})
		grid.rowSpacing = 8
		grid.columnSpacing = 8
		grid.rowAlignment = .firstBaseline
		grid.column(at: 0).xPlacement = .trailing
		grid.frame.size = grid.fittingSize
		return (grid, fields)
	}
}
