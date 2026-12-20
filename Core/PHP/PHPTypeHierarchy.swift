import Foundation

/// The parents (extends, implements, traits) and the descendants of a PHP type, from the index.
nonisolated public enum PHPTypeHierarchy {
	public struct Node: Equatable, Sendable {
		public let name: String
		public let kind: PHPSymbol.Kind?
		/// Where it is declared, nil for a name the index does not know (built in or missing).
		public let path: String?
		public let nameRange: Range<Int32>?
		public var children: [Node]
	}

	/// The most nodes of one tree, so a huge framework does not freeze the panel.
	static let maxNodes = 2000
	static let maxDepth = 40

	static func isType(_ kind: PHPSymbol.Kind) -> Bool {
		[.classType, .interfaceType, .traitType, .enumType].contains(kind)
	}

	/// Types in `source` that cover `offset`, innermost last.
	public static func enclosingTypes(at offset: Int, source: [UInt8]) -> [PHPSymbol] {
		PHPSymbolCollector.symbols(in: PHPParser.parse(source)).filter {
			isType($0.kind) && Int($0.range.lowerBound) <= offset && offset <= Int($0.range.upperBound)
		}
	}

	static func parents(of symbol: PHPSymbol) -> [String] {
		symbol.extends + symbol.implements + symbol.traits
	}

	/// The tree of parents above a type.
	public static func supertypes(of symbol: PHPSymbol, index: PHPIndex) -> [Node] {
		var budget = maxNodes
		return up(symbol, index: index, seen: [symbol.name.lowercased()], depth: 0, budget: &budget)
	}

	private static func up(_ symbol: PHPSymbol, index: PHPIndex, seen: Set<String>, depth: Int, budget: inout Int) -> [Node] {
		guard depth < maxDepth else { return [] }
		var result: [Node] = []
		for name in parents(of: symbol) where budget > 0 {
			budget -= 1
			let plain = name.hasPrefix("\\") ? String(name.dropFirst()) : name
			guard let declaration = index.declarations(of: plain, in: .type).first(where: { isType($0.symbol.kind) }) else {
				result.append(Node(name: plain, kind: nil, path: nil, nameRange: nil, children: []))
				continue
			}
			let key = declaration.symbol.name.lowercased()
			let children = seen.contains(key) ? [] : up(declaration.symbol, index: index, seen: seen.union([key]), depth: depth + 1, budget: &budget)
			result.append(Node(name: declaration.symbol.name, kind: declaration.symbol.kind, path: declaration.path,
			                   nameRange: declaration.symbol.nameRange, children: children))
		}
		return result
	}

	/// The tree of types below a type, direct children first by name.
	public static func subtypes(of name: String, index: PHPIndex) -> [Node] {
		var children: [String: [(path: String, symbol: PHPSymbol)]] = [:]
		for (path, symbols) in index.allSymbols() {
			for symbol in symbols where isType(symbol.kind) {
				for parent in parents(of: symbol) {
					let plain = parent.hasPrefix("\\") ? String(parent.dropFirst()) : parent
					children[plain.lowercased(), default: []].append((path, symbol))
				}
			}
		}
		var budget = maxNodes
		return down(name, children, seen: [name.lowercased()], depth: 0, budget: &budget)
	}

	private static func down(_ name: String, _ map: [String: [(path: String, symbol: PHPSymbol)]], seen: Set<String>,
	                         depth: Int, budget: inout Int) -> [Node] {
		guard depth < maxDepth else { return [] }
		var result: [Node] = []
		let found = (map[name.lowercased()] ?? []).sorted { ($0.symbol.name, $0.path) < ($1.symbol.name, $1.path) }
		for child in found where budget > 0 {
			let key = child.symbol.name.lowercased()
			guard !seen.contains(key) else { continue }
			budget -= 1
			result.append(Node(name: child.symbol.name, kind: child.symbol.kind, path: child.path, nameRange: child.symbol.nameRange,
			                   children: down(child.symbol.name, map, seen: seen.union([key]), depth: depth + 1, budget: &budget)))
		}
		return result
	}
}
