import Foundation

/// The tables and columns of the chosen connection, read once and kept until the schema
/// changes. Only an open connection is asked, completion never connects.
@MainActor
final class SQLSchemaCache {
	private var target: DatabaseTarget?
	private var tables: [SchemaTable]?
	private var columns: [String: [SchemaColumn]] = [:]
	/// Lives as long as the project, so the observer is never removed.
	init() {
		NotificationCenter.default.addObserver(forName: .databaseSchemaDidChange, object: nil, queue: .main) { [weak self] _ in
			MainActor.assumeIsolated { self?.clear() }
		}
	}

	private func clear() {
		tables = nil
		columns = [:]
	}

	func tables(of target: DatabaseTarget, in session: any DatabaseSession) async -> [SchemaTable] {
		if self.target != target {
			self.target = target
			clear()
		}
		if let tables { return tables }
		let found = (try? await session.tables()) ?? []
		tables = found
		return found
	}

	func columns(of table: SchemaTable, in session: any DatabaseSession) async -> [SchemaColumn] {
		if let known = columns[table.displayName] { return known }
		let found = (try? await session.columns(of: table)) ?? []
		columns[table.displayName] = found
		return found
	}
}

extension Project {
	/// Names of the chosen connection and keywords in an SQL file.
	func sqlCompletion(for doc: FileDocument) -> LocalCompletion? {
		guard doc.text.language?.name == SyntaxLanguage.sql.name else { return nil }
		return { [weak self] offset, rope in
			// A dump of megabytes is not parsed on every key.
			guard let self, rope.byteCount <= 1 << 19 else { return CompletionList(.null) }
			let panel = query, schema = sqlSchema
			let dialect = panel.dialect
			guard let analysis = SQLCompletion.analyze(rope.string, caret: offset, dialect: dialect) else { return CompletionList(.null) }
			var tables: [SchemaTable] = []
			var read: (SchemaTable) async -> [SchemaColumn] = { _ in [] }
			if let target = panel.chosen, let session = databases.openSession(for: target) {
				tables = await schema.tables(of: target, in: session)
				read = { [schema] table in await schema.columns(of: table, in: session) }
			}
			let found = await SQLCompletion.proposals(for: analysis, tables: tables, dialect: dialect, columns: read)
			let items = found.enumerated().map { number, proposal -> JSONValue in
				var json: [String: JSONValue] = [
					"label": .string(proposal.label), "filterText": .string(proposal.label),
					"insertText": .string(proposal.insertText), "sortText": .string(String(100_000 + number)),
					"kind": .number(proposal.kind == .column ? 5 : proposal.kind == .table ? 7 : 14),
				]
				if let detail = proposal.detail { json["detail"] = .string(detail) }
				return .object(json)
			}
			var list = CompletionList(["isIncomplete": .bool(false), "items": .array(items)])
			list.silentWords = SQLCompletion.silentWords
			return list
		}
	}
}
