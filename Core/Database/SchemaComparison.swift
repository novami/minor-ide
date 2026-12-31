import Foundation

/// One thing in which a database is not as the migrations leave it.
nonisolated struct SchemaDifference: Sendable, Equatable {
	enum Kind: Int, Sendable, CaseIterable {
		/// Only the migrations have it.
		case missing
		case differs
		/// Only the database has it.
		case extra
		/// The migrations change the table in a way that was not understood.
		case unsure
	}

	enum Subject: Sendable, Equatable {
		case table
		case column(byMigrations: SchemaColumn?, inDatabase: SchemaColumn?)
		case key(byMigrations: TableStructure.ForeignKey?, inDatabase: TableStructure.ForeignKey?)
		case index(byMigrations: TableStructure.Index?, inDatabase: TableStructure.Index?)
	}

	let kind: Kind
	/// As the migrations name it, as the database does when they do not know it.
	let table: SchemaTable
	let subject: Subject
	/// What differs of a column that both have, besides the primary key.
	var hasOtherType = false, hasOtherNull = false, hasOtherDefault = false
	/// Of the column, in SQL.
	var defaultByMigrations: String?, defaultInDatabase: String?

	/// The column, or the columns of the foreign key or the index.
	var columns: [String] {
		switch subject {
		case .table: []
		case .column(let mine, let theirs): [mine?.name ?? theirs?.name ?? ""]
		case .key(let mine, let theirs): mine?.columns ?? theirs?.columns ?? []
		case .index(let mine, let theirs): mine?.columns ?? theirs?.columns ?? []
		}
	}
}

/// Compares tables, columns with their default values, foreign keys and indexes. Of an index the columns and whether it is
/// unique count, not its name, order, condition or expressions. Views, triggers and procedures are not compared.
nonisolated enum SchemaComparison {
	/// By kinds, tables in the order of their names and columns in that of the migrations.
	static func differences(_ migrations: MigrationSchema, _ database: [TableStructure], dialect: SQLStatements.Dialect) -> [SchemaDifference] {
		func byName(_ tables: [TableStructure]) -> [String: TableStructure] {
			Dictionary(tables.map { ($0.table.displayName.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
		}
		let mine = byName(migrations.structures), theirs = byName(database), views = Set(migrations.views.map { $0.displayName.lowercased() })
		var found: [SchemaDifference] = []
		for name in Set(mine.keys).union(theirs.keys).sorted() {
			switch (mine[name], theirs[name]) {
			case (let mine?, _) where !migrations.isCertain(mine.table): found.append(.init(kind: .unsure, table: mine.table, subject: .table))
			case (let mine?, let theirs?):
				found += columns(mine, theirs, dialect)
				if migrations.hasCertainKeys(mine.table) { found += keys(mine, theirs) }
				if migrations.hasCertainIndexes(mine.table) { found += indexes(mine, theirs, dialect) }
			case (let mine?, nil): found.append(.init(kind: .missing, table: mine.table, subject: .table))
			case (nil, let theirs?):
				if MigrationSchema.records.contains(theirs.table.name.lowercased()) || views.contains(name) { continue }
				// Code that was not read may have made it.
				found.append(.init(kind: migrations.isComplete ? .extra : .unsure, table: theirs.table, subject: .table))
			case (nil, nil): break
			}
		}
		return SchemaDifference.Kind.allCases.flatMap { kind in found.filter { $0.kind == kind } }
	}

	/// Tables on both sides whose foreign keys or indexes `differences` leaves out, because the migrations change them in a way that
	/// was not understood.
	static func skipped(_ migrations: MigrationSchema, _ database: [TableStructure]) -> [SchemaTable] {
		let real = Set(database.map { $0.table.displayName.lowercased() })
		return migrations.structures.map(\.table).filter { table in
			real.contains(table.displayName.lowercased()) && migrations.isCertain(table) && !(migrations.hasCertainKeys(table) && migrations.hasCertainIndexes(table))
		}
	}

	private static func columns(_ mine: TableStructure, _ theirs: TableStructure, _ dialect: SQLStatements.Dialect) -> [SchemaDifference] {
		let real = Dictionary(theirs.columns.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
		let known = Set(mine.columns.map { $0.name.lowercased() })
		return mine.columns.compactMap { column in
			let name = column.name.lowercased()
			guard let other = real[name] else {
				return SchemaDifference(kind: .missing, table: mine.table, subject: .column(byMigrations: column, inDatabase: nil), defaultByMigrations: mine.defaults[name])
			}
			let hasOtherType = !isSameType(column.type, other.type, dialect)
			let hasOtherNull = Self.hasOtherNull(column, other, dialect)
			let hasOtherDefault = !DefaultValue.isSame(mine.defaults[name], theirs.defaults[name], type: canonical(column.type, dialect), dialect)
			guard hasOtherType || hasOtherNull || hasOtherDefault || column.primaryKey != other.primaryKey else { return nil }
			return SchemaDifference(kind: .differs, table: mine.table, subject: .column(byMigrations: column, inDatabase: other),
			                        hasOtherType: hasOtherType, hasOtherNull: hasOtherNull, hasOtherDefault: hasOtherDefault,
			                        defaultByMigrations: mine.defaults[name], defaultInDatabase: theirs.defaults[name])
		} + theirs.columns.filter { !known.contains($0.name.lowercased()) }.map {
			SchemaDifference(kind: .extra, table: mine.table, subject: .column(byMigrations: nil, inDatabase: $0), defaultInDatabase: theirs.defaults[$0.name.lowercased()])
		}
	}

	private static func hasOtherNull(_ mine: SchemaColumn, _ theirs: SchemaColumn, _ dialect: SQLStatements.Dialect) -> Bool {
		// Servers differ in what they say of a column of the primary key.
		if mine.notNull == theirs.notNull || mine.primaryKey || theirs.primaryKey { return false }
		// By its settings a server makes this type NOT NULL by itself.
		return !(dialect == .mysql && !mine.notNull && mine.type.lowercased().hasPrefix("timestamp"))
	}

	private static func keys(_ mine: TableStructure, _ theirs: TableStructure) -> [SchemaDifference] {
		// By the columns, two keys of the same ones are rare. The name says nothing, servers make it up.
		func byColumns(_ keys: [TableStructure.ForeignKey]) -> [[String]: TableStructure.ForeignKey] {
			Dictionary(keys.map { ($0.columns.map { $0.lowercased() }, $0) }, uniquingKeysWith: { first, _ in first })
		}
		let real = byColumns(theirs.keys), known = byColumns(mine.keys)
		func difference(_ kind: SchemaDifference.Kind, _ one: TableStructure.ForeignKey?, _ other: TableStructure.ForeignKey?) -> SchemaDifference {
			SchemaDifference(kind: kind, table: mine.table, subject: .key(byMigrations: one, inDatabase: other))
		}
		func isSame(_ one: TableStructure.ForeignKey, _ other: TableStructure.ForeignKey) -> Bool {
			guard one.target.caseInsensitiveCompare(other.target) == .orderedSame else { return false }
			// None are written for the primary key.
			return one.targetColumns.isEmpty || other.targetColumns.isEmpty || one.targetColumns.map { $0.lowercased() } == other.targetColumns.map { $0.lowercased() }
		}
		return mine.keys.compactMap { key in
			guard let other = real[key.columns.map { $0.lowercased() }] else { return difference(.missing, key, nil) }
			return isSame(key, other) ? nil : difference(.differs, key, other)
		} + theirs.keys.filter { known[$0.columns.map { $0.lowercased() }] == nil }.map { difference(.extra, nil, $0) }
	}

	private static func indexes(_ mine: TableStructure, _ theirs: TableStructure, _ dialect: SQLStatements.Dialect) -> [SchemaDifference] {
		func lowered(_ columns: [String]) -> [String] { columns.map { $0.lowercased() } }
		func isSame(_ one: TableStructure.Index, _ other: TableStructure.Index) -> Bool { one.kind == other.kind && lowered(one.columns) == lowered(other.columns) }
		func own(_ table: TableStructure) -> [TableStructure.Index] {
			let primary = Set(table.columns.filter(\.primaryKey).map { $0.name.lowercased() })
			return table.indexes.enumerated().filter { at, index in
				// A server may leave out one that is the same as the primary key.
				!(index.kind == .unique && Set(lowered(index.columns)) == primary) && !table.indexes[..<at].contains { isSame($0, index) }
			}.map(\.element)
		}
		// MySQL makes an index for a foreign key by itself and drops it when another is enough. The key says it all.
		let keyed = dialect == .mysql ? Set((mine.keys + theirs.keys).map { lowered($0.columns) }) : []
		func isOfKey(_ index: TableStructure.Index) -> Bool { index.kind == .plain && keyed.contains(lowered(index.columns)) }
		func difference(_ kind: SchemaDifference.Kind, _ one: TableStructure.Index?, _ other: TableStructure.Index?) -> SchemaDifference {
			SchemaDifference(kind: kind, table: mine.table, subject: .index(byMigrations: one, inDatabase: other))
		}
		let known = own(mine)
		var extra = own(theirs).filter { index in !known.contains { isSame($0, index) } }
		let real = own(theirs)
		let found = known.compactMap { index -> SchemaDifference? in
			if real.contains(where: { isSame($0, index) }) { return nil }
			if let at = extra.firstIndex(where: { lowered($0.columns) == lowered(index.columns) }) {
				return isOfKey(index) ? nil : difference(.differs, index, extra.remove(at: at))
			}
			return isOfKey(index) ? nil : difference(.missing, index, nil)
		}
		return found + extra.filter { !isOfKey($0) }.map { difference(.extra, nil, $0) }
	}

	// MARK: Types

	static func isSameType(_ one: String, _ other: String, _ dialect: SQLStatements.Dialect) -> Bool {
		let one = canonical(one, dialect), other = canonical(other, dialect)
		if one == other { return true }
		// MariaDB keeps JSON as a text. A generated column may come without a type.
		return dialect == .mysql && Set([one, other]) == ["json", "longtext"] || one.isEmpty || other.isEmpty
	}

	/// One name for a type that a server knows by several, as it shows it: `INT(11)` and `integer` are `int`.
	static func canonical(_ type: String, _ dialect: SQLStatements.Dialect) -> String {
		var (name, size, rest) = parts(of: type)
		switch dialect {
		case .mysql: mysql(&name, &size, &rest)
		case .postgresql: postgresql(&name, &size, &rest)
		case .sqlite, .redis: break
		}
		return ([name + (size.map { "(\($0))" } ?? "")] + rest).joined(separator: " ")
	}

	/// `DECIMAL(10, 2) unsigned` is `decimal`, `10,2` and `unsigned`. Letters keep their case only in quotes.
	private static func parts(of type: String) -> (name: String, size: String?, rest: [String]) {
		var before = "", inside = "", after = "", quote: Character?, depth = 0, isPast = false
		for character in type {
			var character = character
			if let open = quote {
				if character == open { quote = nil }
			} else if character == "'" {
				quote = character
			} else if character == "(" {
				depth += 1
				if depth == 1, !isPast { continue }
			} else if character == ")" {
				depth -= 1
				if depth == 0, !isPast { isPast = true; continue }
			} else if character == "\"" || character.isWhitespace && depth > 0 {
				continue
			} else {
				character = character.isWhitespace ? " " : Character(character.lowercased())
			}
			if isPast { after.append(character) } else if depth > 0 { inside.append(character) } else { before.append(character) }
		}
		func words(_ text: String) -> [String] { text.split(separator: " ").map(String.init) }
		return (words(before).joined(separator: " "), inside.isEmpty ? nil : inside, words(after))
	}

	private static func mysql(_ name: inout String, _ size: inout String?, _ rest: inout [String]) {
		// Without a size these words follow the name directly.
		var words = name.split(separator: " ").map(String.init)
		let marks = words.filter { ["unsigned", "signed", "zerofill", "binary"].contains($0) }
		if words.count > marks.count { words.removeAll(where: marks.contains) }
		name = words.joined(separator: " ")
		if name != "binary" { rest = marks + rest }
		rest.removeAll { $0 == "signed" || $0 == "binary" }
		if rest.contains("zerofill"), !rest.contains("unsigned") { rest.insert("unsigned", at: 0) }
		let names = [
			"integer": "int", "int4": "int", "int8": "bigint", "int2": "smallint", "int1": "tinyint", "int3": "mediumint", "middleint": "mediumint", "bool": "tinyint",
			"boolean": "tinyint", "dec": "decimal", "numeric": "decimal", "fixed": "decimal", "double precision": "double", "real": "double", "float8": "double",
			"float4": "float", "character": "char", "nchar": "char", "national char": "char", "national character": "char", "character varying": "varchar",
			"varcharacter": "varchar", "nvarchar": "varchar", "national varchar": "varchar", "char varying": "varchar", "long varchar": "mediumtext", "long": "mediumtext",
			"long varbinary": "mediumblob",
		]
		name = names[name] ?? name
		switch name {
		case "serial": (name, rest) = ("bigint", ["unsigned"])
		// The size only told how wide to print a number, newer servers do not keep it.
		case "tinyint", "smallint", "mediumint", "int", "bigint", "year": size = nil
		case "decimal": size = size.map { $0.contains(",") ? $0 : $0 + ",0" } ?? "10,0"
		case "char", "binary", "bit": size = size ?? "1"
		case "datetime", "timestamp", "time": if size == "0" { size = nil }
		// The server takes the smallest type that is enough.
		case "text", "blob":
			guard let length = size.flatMap(Int.init) else { break }
			size = nil
			let bytes = name == "text" ? length * 4 : length
			name = (bytes < 1 << 8 ? "tiny" : bytes < 1 << 16 ? "" : bytes < 1 << 24 ? "medium" : "long") + name
		default: break
		}
	}

	private static func postgresql(_ name: inout String, _ size: inout String?, _ rest: inout [String]) {
		if name.hasPrefix("public.") { name.removeFirst(7) }
		if name.hasPrefix("pg_catalog.") { name.removeFirst(11) }
		// The server keeps neither the dimensions of an array nor their sizes.
		let isArray = name.contains("[") || name.hasSuffix(" array") || rest.contains { $0.contains("[") || $0 == "array" }
		if isArray {
			name = String(name.prefix { $0 != "[" })
			if name.hasSuffix(" array") { name.removeLast(6) }
			rest = rest.map { String($0.prefix { $0 != "[" }) }.filter { !$0.isEmpty && $0 != "array" }
		}
		// `timestamp with time zone` is as good as `timestamp(6) with time zone`.
		for word in ["with", "without"] {
			guard let at = name.range(of: " \(word) time zone") else { continue }
			name.removeSubrange(at)
			rest = [word, "time", "zone"] + rest
		}
		let names = [
			"int": "integer", "int4": "integer", "serial": "integer", "serial4": "integer", "int8": "bigint", "bigserial": "bigint", "serial8": "bigint",
			"int2": "smallint", "smallserial": "smallint", "serial2": "smallint", "varchar": "character varying", "char varying": "character varying",
			"char": "character", "bpchar": "character", "decimal": "numeric", "dec": "numeric", "bool": "boolean", "float8": "double precision", "float4": "real",
			"varbit": "bit varying", "nchar": "character", "national char": "character", "national character": "character", "nchar varying": "character varying",
			"national char varying": "character varying", "national character varying": "character varying",
		]
		name = names[name] ?? name
		switch name {
		case "timestamptz", "timetz": (name, rest) = (String(name.dropLast(2)), ["with", "time", "zone"] + rest)
		case "timestamp", "time": if !rest.starts(with: ["with"]), !rest.starts(with: ["without"]) { rest = ["without", "time", "zone"] + rest }
		case "character", "bit": size = size ?? "1"
		case "numeric": size = size.map { $0.contains(",") ? $0 : $0 + ",0" }
		case "float":
			name = size.flatMap(Int.init).map { $0 <= 24 } == true ? "real" : "double precision"
			size = nil
		default: break
		}
		if isArray { rest.append("[]") }
	}
}
