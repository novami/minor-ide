import Foundation
import Synchronization

/// Finds where the code of a project names a table or column of a database: in SQL files, in statements of PHP and Go,
/// in strings that `Nette\Database` reads and at the columns of its rows.
nonisolated struct PHPSchemaUsages: Sendable {
	let table: SchemaTable
	let column: String?
	let dialect: SQLStatements.Dialect
	private let tables: [SchemaTable]
	/// Columns in lowercase by the names of tables.
	private let columns: [String: Set<String>]
	private let database: PHPDatabase

	/// `more` are columns of tables that are not among the structures, which leave out views.
	init(of table: SchemaTable, column: String?, in structures: [TableStructure], tables: [SchemaTable], more: [String: [SchemaColumn]] = [:],
	     dialect: SQLStatements.Dialect) {
		self.table = table
		self.column = column
		self.dialect = dialect
		self.tables = tables
		var columns = more.mapValues { Set($0.map { $0.name.lowercased() }) }
		for one in structures { columns[one.table.displayName] = Set(one.columns.map { $0.name.lowercased() }) }
		self.columns = columns
		database = PHPDatabase(structures, dialect: dialect)
	}

	private var name: String { column ?? table.name }

	/// Whether the name is the one looked for, as `SchemaName.find` would tell.
	private func matches(_ name: SQLCompletion.SchemaName) -> Bool {
		guard name.column?.lowercased() == column?.lowercased() else { return false }
		for reference in name.tables.prefix(SQLCompletion.SchemaName.maxTables) {
			guard let found = SQLCompletion.table(reference, in: tables) else { continue }
			guard let column else { return found == table }
			if columns[found.displayName]?.contains(column.lowercased()) == true { return found == table }
		}
		return false
	}

	/// The places in the text of an SQL file.
	func places(inSQL text: String) -> [Range<Int>] {
		let bytes = Array(text.utf8), needle = Array(name.utf8)
		guard PHPUsages.contains(bytes, needle) else { return [] }
		return SQLStatements.ranges(in: text, dialect: dialect).flatMap { range in
			places(in: Array(bytes[range]), needle).map { $0.lowerBound + range.lowerBound..<$0.upperBound + range.lowerBound }
		}
	}

	/// The places in a Go file.
	func places(inGo source: [UInt8]) -> [Range<Int>] {
		let needle = Array(name.utf8)
		guard PHPUsages.contains(source, needle) else { return [] }
		return places(in: EmbeddedSQL.all(inGo: source), needle)
	}

	private func places(in statements: [EmbeddedSQL], _ needle: [UInt8]) -> [Range<Int>] {
		statements.flatMap { one in
			places(in: one.sql, needle).map { $0.lowerBound + one.range.lowerBound..<$0.upperBound + one.range.lowerBound }
		}
	}

	private func places(in statement: [UInt8], _ needle: [UInt8]) -> [Range<Int>] {
		guard PHPUsages.contains(statement, needle) else { return [] }
		return SQLCompletion.schemaNames(name, in: statement, dialect: dialect).filter { matches($0.meaning) }.map(\.range)
	}

	/// The places in PHP files and templates, read on several processor cores. `read` gives the current text of a file,
	/// `unsaved` only that of files the index has an older text of.
	func places(in files: [String], index: PHPIndex, unsaved: @escaping @Sendable (String) -> [UInt8]? = { _ in nil },
	            read: @Sendable (String) -> [UInt8]?) -> [PHPUsages.Usage] {
		let needle = Array(name.utf8), next = Mutex(0), found = Mutex<[Int: [PHPUsages.Usage]]>([:])
		DispatchQueue.concurrentPerform(iterations: min(PHPIndexer.parsers, files.count)) { _ in
			var parsed: [String: [PHPSymbol]] = [:]
			while true {
				let at = next.withLock { next in
					defer { next += 1 }
					return next
				}
				guard at < files.count else { return }
				guard let text = autoreleasepool(invoking: { read(files[at]) }), PHPUsages.contains(text, needle) else { continue }
				let view = PHPReading(files[at], text, index: index), tree = PHPParser.parse(view.source)
				var finder = PHPDefinition(index: index, path: files[at], unsaved: unsaved, tree: tree)
				finder.followsTraitUsers = true
				finder.database = database
				finder.bound = view.latte?.bound ?? [:]
				finder.parsed = parsed
				finder.parsed[files[at]] = PHPSymbolCollector.symbols(in: tree)
				let places = view.original(places(in: &finder, needle).map { Int32($0.lowerBound)..<Int32($0.upperBound) })
				parsed = finder.parsed
				if !places.isEmpty { found.withLock { $0[at] = places.map { .init(path: files[at], range: $0) } } }
			}
		}
		return found.withLock { found in files.indices.flatMap { found[$0] ?? [] } }
	}

	private func places(in finder: inout PHPDefinition, _ needle: [UInt8]) -> [Range<Int>] {
		let tree = finder.tree, statements = EmbeddedSQL.all(in: tree)
		var result = places(in: statements, needle)
		let start = finder
		for (at, token) in tree.tokens.enumerated() where token.kind == .string || column != nil && token.kind == .ident {
			let range = Int(token.start)..<Int(token.end)
			guard range.count >= needle.count, token.kind == .string || range.count == needle.count, PHPUsages.contains(Array(tree.source[range]), needle),
			      !statements.contains(where: { $0.range.overlaps(range) }) else { continue }
			finder.budget = start.budget
			finder.scope = start.scope
			finder.readScope(before: at)
			finder.locate(at)
			for place in Self.words(needle, in: tree.source, range) {
				if let meaning = finder.schemaName(before: at, at: place.lowerBound), matches(meaning) { result.append(place) }
			}
			if column == nil, let named = finder.tableConstant(), matches(.init(tables: [.init(written: named)])) {
				result.append(range.lowerBound + 1..<range.upperBound - 1)
			}
		}
		return result
	}

	/// Whole words in a part of the source.
	private static func words(_ needle: [UInt8], in source: [UInt8], _ range: Range<Int>) -> [Range<Int>] {
		guard !needle.isEmpty, range.count >= needle.count else { return [] }
		return (range.lowerBound...(range.upperBound - needle.count)).compactMap { start in
			let end = start + needle.count
			guard start == 0 || !PHPCompletion.isWord(source[start - 1]), end == source.count || !PHPCompletion.isWord(source[end]),
			      PHPUsages.contains(Array(source[start..<end]), needle) else { return nil }
			return start..<end
		}
	}
}

nonisolated extension PHPDefinition {
	/// The name in the string at hand when it is the value of a constant that `table(self::Name)` takes.
	func tableConstant() -> String? {
		guard chain.count > 1, let node = chain.last, tree.nodes[chain[chain.count - 2]].kind == .constElement else { return nil }
		let parts = tree.children(of: chain[chain.count - 2])
		guard parts.count > 1, parts[1] == node, let value = tree.constantText(node) else { return nil }
		let name = tree.text(of: parts[0])
		let isTaken = tree.nodes.indices.contains { index in
			guard tree.nodes[index].kind == .methodCall else { return false }
			let call = tree.children(of: index)
			guard call.count > 2, tree.text(of: call[1]).lowercased() == "table", let argument = tree.children(of: call[2]).first,
			      tree.nodes[argument].kind == .classConstFetch else { return false }
			return tree.children(of: argument).last.map { tree.text(of: $0) } == name && tree.constantText(argument) == value
		}
		return isTaken ? value : nil
	}
}
