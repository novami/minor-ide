import Foundation

/// A table with what a diagram shows of it.
nonisolated public struct TableStructure: Sendable, Equatable {
	public struct ForeignKey: Sendable, Equatable {
		public let columns: [String]
		/// `displayName` of the referenced table.
		public let target: String
		/// Empty for its primary key.
		public let targetColumns: [String]
	}

	public struct Index: Sendable, Equatable {
		public enum Kind: String, Sendable { case plain = "INDEX", unique = "UNIQUE", fulltext = "FULLTEXT", spatial = "SPATIAL" }

		/// Stands in the place of an expression.
		public static let expression = "(…)"

		public let name: String
		public let columns: [String]
		public let kind: Kind
	}

	public let table: SchemaTable
	public var columns: [SchemaColumn] = []
	public var keys: [ForeignKey] = []
	/// Without that of the primary key.
	public var indexes: [Index] = []
	/// Default values in SQL by the names of columns in lowercase.
	public var defaults: [String: String] = [:]

	/// Rows of columns (schema, table, name, type, not null, primary key) and of the columns of foreign keys
	/// (schema, table, key, column, referenced schema, table and column), each in its order. So are the columns of indexes.
	static func assemble(_ tables: [SchemaTable], columns: [(table: String, column: SchemaColumn)],
	                     keys: [(table: String, key: String, column: String, target: String, targetColumn: String)],
	                     indexes: [(table: String, name: String, kind: Index.Kind, column: String?)] = [],
	                     defaults: [(table: String, column: String, value: String)] = []) -> [TableStructure] {
		var result = tables.filter { !$0.isView }.map { TableStructure(table: $0) }
		let places = Dictionary(result.enumerated().map { ($1.table.displayName, $0) }, uniquingKeysWith: { first, _ in first })
		for one in columns { places[one.table].map { result[$0].columns.append(one.column) } }
		var last: (table: String, key: String)?
		for one in keys {
			guard let at = places[one.table] else { continue }
			let target = one.targetColumn.isEmpty ? [] : [one.targetColumn]
			if let last, last == (one.table, one.key), let key = result[at].keys.popLast() {
				result[at].keys.append(ForeignKey(columns: key.columns + [one.column], target: key.target, targetColumns: key.targetColumns + target))
			} else {
				result[at].keys.append(ForeignKey(columns: [one.column], target: one.target, targetColumns: target))
			}
			last = (one.table, one.key)
		}
		for one in indexes {
			guard let at = places[one.table] else { continue }
			var columns = [one.column ?? Index.expression]
			if let known = result[at].indexes.last, known.name == one.name {
				columns = known.columns + columns
				result[at].indexes.removeLast()
			}
			result[at].indexes.append(Index(name: one.name, columns: columns, kind: one.kind))
		}
		for one in defaults { places[one.table].map { result[$0].defaults[one.column.lowercased()] = one.value } }
		return result
	}
}

/// Where the tables of a diagram stand: a referenced table left of those that refer to it, related ones
/// near each other, separate groups side by side.
nonisolated enum DiagramLayout {
	static let gap = CGSize(width: 90, height: 28)
	static let margin: CGFloat = 40

	/// The origins of boxes of `sizes`. A link leads from a table to the one it refers to.
	static func origins(_ sizes: [CGSize], links: [(from: Int, to: Int)]) -> [CGPoint] {
		var targets = Array(repeating: Set<Int>(), count: sizes.count), sources = targets
		for link in links where link.from != link.to && sizes.indices.contains(link.from) && sizes.indices.contains(link.to) {
			targets[link.from].insert(link.to)
			sources[link.to].insert(link.from)
		}
		var origins = Array(repeating: CGPoint.zero, count: sizes.count)
		var groups: [(members: [Int], size: CGSize)] = []
		for members in self.groups(targets, sources) {
			let (places, size) = place(members, sizes, targets, sources)
			for (member, origin) in zip(members, places) { origins[member] = origin }
			groups.append((members, size))
		}
		// The large groups first, then rows of single tables of a similar height.
		let order = groups.indices.sorted {
			let (a, b) = (groups[$0], groups[$1])
			return (a.members.count > 1 ? 1 : 0, a.size.height, b.members[0]) > (b.members.count > 1 ? 1 : 0, b.size.height, a.members[0])
		}
		let area = groups.reduce(0) { $0 + ($1.size.width + gap.width) * ($1.size.height + gap.height) }
		let width = max((area * 1.6).squareRoot(), groups.map(\.size.width).max() ?? 0)
		var at = CGPoint(x: margin, y: margin), rowHeight: CGFloat = 0
		for index in order {
			let group = groups[index]
			if at.x > margin, at.x + group.size.width > margin + width {
				at = CGPoint(x: margin, y: at.y + rowHeight + gap.height * 1.5)
				rowHeight = 0
			}
			for member in group.members { origins[member] = CGPoint(x: origins[member].x + at.x, y: origins[member].y + at.y) }
			at.x += group.size.width + gap.width / 2
			rowHeight = max(rowHeight, group.size.height)
		}
		return origins
	}

	/// Tables connected by links, directly or through others.
	private static func groups(_ targets: [Set<Int>], _ sources: [Set<Int>]) -> [[Int]] {
		var seen = Array(repeating: false, count: targets.count), result: [[Int]] = []
		for start in targets.indices where !seen[start] {
			var members: [Int] = [], open = [start]
			seen[start] = true
			while let one = open.popLast() {
				members.append(one)
				for next in targets[one].union(sources[one]) where !seen[next] {
					seen[next] = true
					open.append(next)
				}
			}
			result.append(members.sorted())
		}
		return result
	}

	/// The places of one group from zero and its size.
	private static func place(_ members: [Int], _ sizes: [CGSize], _ targets: [Set<Int>], _ sources: [Set<Int>]) -> ([CGPoint], CGSize) {
		var layers = self.layers(members, targets, sources)
		var middle: [Int: CGFloat] = [:]
		func stack(_ layer: [Int]) {
			let height = layer.reduce(-gap.height) { $0 + sizes[$1].height + gap.height }
			var y = -height / 2
			for one in layer {
				middle[one] = y + sizes[one].height / 2
				y += sizes[one].height + gap.height
			}
		}
		layers.forEach(stack)
		// Each layer is ordered by the middle of what it is connected to, there and back.
		for round in 0..<6 {
			for at in round.isMultiple(of: 2) ? Array(layers.indices) : layers.indices.reversed() {
				let wish = Dictionary(uniqueKeysWithValues: layers[at].map { one -> (Int, CGFloat) in
					let near = targets[one].union(sources[one])
					return (one, near.reduce(0) { $0 + (middle[$1] ?? 0) } / CGFloat(max(near.count, 1)))
				})
				layers[at].sort { (wish[$0] ?? 0, $0) < (wish[$1] ?? 0, $1) }
				stack(layers[at])
			}
		}
		// A long layer goes into more columns, so the group is not a narrow tower.
		let area = members.reduce(0) { $0 + (sizes[$1].width + gap.width) * (sizes[$1].height + gap.height) }
		let limit = max(area.squareRoot(), members.map { sizes[$0].height }.max() ?? 0)
		var columns: [[Int]] = []
		for layer in layers {
			var column: [Int] = [], height: CGFloat = 0
			for one in layer {
				if !column.isEmpty, height + sizes[one].height > limit {
					columns.append(column)
					(column, height) = ([], 0)
				}
				column.append(one)
				height += sizes[one].height + gap.height
			}
			columns.append(column)
		}
		columns.forEach(stack)
		var places: [Int: CGPoint] = [:], x: CGFloat = 0
		let top = members.map { (middle[$0] ?? 0) - sizes[$0].height / 2 }.min() ?? 0
		var bottom: CGFloat = 0
		for column in columns {
			for one in column {
				let y = (middle[one] ?? 0) - sizes[one].height / 2 - top
				places[one] = CGPoint(x: x, y: y)
				bottom = max(bottom, y + sizes[one].height)
			}
			x += (column.map { sizes[$0].width }.max() ?? 0) + gap.width
		}
		return (members.map { places[$0] ?? .zero }, CGSize(width: x - gap.width, height: bottom))
	}

	/// Each table one layer after the last one it refers to. A circle is cut at the most referenced table.
	private static func layers(_ members: [Int], _ targets: [Set<Int>], _ sources: [Set<Int>]) -> [[Int]] {
		var waits = Dictionary(uniqueKeysWithValues: members.map { ($0, targets[$0].count) })
		var layer = Dictionary(uniqueKeysWithValues: members.map { ($0, 0) })
		var ready = members.filter { targets[$0].isEmpty }, left = Set(members)
		while !left.isEmpty {
			if ready.isEmpty, let cut = left.max(by: { (sources[$0].count, $1) < (sources[$1].count, $0) }) { ready = [cut] }
			guard let one = ready.popLast() else { break }
			guard left.remove(one) != nil else { continue }
			for source in sources[one] where left.contains(source) {
				layer[source] = max(layer[source] ?? 0, (layer[one] ?? 0) + 1)
				waits[source, default: 1] -= 1
				if waits[source] == 0 { ready.append(source) }
			}
		}
		// Layers left empty by a cut are skipped.
		return Dictionary(grouping: members) { layer[$0] ?? 0 }.sorted { $0.key < $1.key }.map(\.value)
	}
}
