/// Who calls a PHP function or method, and what it calls. One level at a time: the caller asks
/// again for each item it opens.
///
/// A call is found where `PHPDefinition` knows the class of the object. A call that only may lead to
/// the method (an object of an unknown type, or typed as a parent or an interface) is listed as
/// uncertain. Names in strings and callable arrays are not calls.
nonisolated public struct PHPCallHierarchy {
	public struct Item: Equatable, Sendable {
		public enum Kind: Equatable, Sendable {
			case function, method
			/// Code outside functions, a template or a NEON file.
			case file
		}

		public let kind: Kind
		/// Without the namespace or the class.
		public let name: String
		/// The fully qualified class of a method (empty for an anonymous one) or the namespace of a
		/// function, nil when unknown.
		public let type: String?
		/// Where it is declared, nil for something the index does not know.
		public let path: String?
		public let nameRange: Range<Int32>?
		/// The called names, in the caller's file.
		public var calls: [Range<Int32>] = []
		public var isCertain = true

		/// Tells whether two items are the same declaration.
		public var key: String {
			let start = type?.isEmpty == true ? nameRange.map { String($0.lowerBound) } ?? "" : ""
			return [path ?? "", type?.lowercased() ?? "", name.lowercased(), start].joined(separator: "|")
		}
	}

	/// The most items of one level.
	static let maxItems = 1000
	private static let constructor = "__construct"

	let index: PHPIndex
	/// A file's current text.
	let read: (String) -> [UInt8]?

	public init(index: PHPIndex, read: @escaping (String) -> [UInt8]?) {
		(self.index, self.read) = (index, read)
	}

	/// The function or method named at the byte `offset`, the constructor for the class after `new`,
	/// else the one around the offset.
	public func item(at offset: Int, source: [UInt8], path: String) -> Item? {
		let reading = PHPReading(path, source, index: index)
		var finder = finder(path, reading)
		for place in reading.offsets(of: offset) {
			let found = finder.find(at: place)
			if let callable = found.first(where: { [.function, .method].contains($0.symbol.kind) }) {
				return item(callable, finder: finder)
			}
			if finder.chain.dropLast().last.map({ finder.tree.nodes[$0].kind }) == .newExpression,
			   let constructor = finder.search(Self.constructor, [.method], in: found.map { ($0.path, $0.symbol) }).first {
				return item(constructor, finder: finder)
			}
		}
		guard reading.isPHP, let token = finder.tree.tokens.lastIndex(where: { Int($0.start) <= offset }) else { return nil }
		finder.scope = PHPNameScope()
		finder.readScope(before: token)
		finder.locate(token)
		return finder.enclosingCallable()
	}

	// MARK: Callers

	/// What calls `item` in `files`, the certain callers first.
	public func callers(of item: Item, files: [String]) -> [Item] {
		guard let path = item.path, let target = Target(item, path: path, in: self) else { return [] }
		var parsed: [String: [PHPSymbol]] = [:]
		var result: [Item] = []
		for file in Set(files + (path.hasPrefix("/") ? [] : [path])).sorted() where result.count < Self.maxItems {
			guard let text = read(file), target.needles.contains(where: { PHPUsages.contains(text, $0) }) else { continue }
			let reading = PHPReading(file, text, index: index)
			var finder = finder(file, reading, parsed: parsed)
			result += callers(of: target, in: &finder, reading)
			parsed = finder.parsed
		}
		return result.filter(\.isCertain) + result.filter { !$0.isCertain }
	}

	private func callers(of target: Target, in finder: inout PHPDefinition, _ reading: PHPReading) -> [Item] {
		var found: [(item: Item, certain: [Range<Int32>], possible: [Range<Int32>])] = []
		finder.eachCall(under: 0, named: target.name) { finder, call in
			guard let isCertain = target.isCalled(by: call), let range = reading.original([call.range]).first else { return }
			let caller = (reading.isPHP ? finder.enclosingCallable() : nil)
				?? Item(kind: .file, name: PHPCallHierarchy.fileName(finder.path), type: nil, path: finder.path, nameRange: nil)
			let known = found.firstIndex { $0.item == caller } ?? found.count
			if known == found.count { found.append((caller, [], [])) }
			if isCertain { found[known].certain.append(range) } else { found[known].possible.append(range) }
		}
		return found.map { entry in
			var item = entry.item
			item.isCertain = !entry.certain.isEmpty
			item.calls = Set(entry.certain.isEmpty ? entry.possible : entry.certain).sorted { $0.lowerBound < $1.lowerBound }
			return item
		}.sorted { ($0.calls.first?.lowerBound ?? 0) < ($1.calls.first?.lowerBound ?? 0) }
	}

	/// What a call must lead to.
	private struct Target {
		/// Lowercase.
		let name: String
		/// A file without any of them holds no call.
		let needles: [[UInt8]]
		private let exact: PHPUsages.Target
		/// The methods it overrides or implements, and the types they are reached through (lowercase).
		private var overridden: Set<PHPUsages.Target> = []
		private var ancestors: Set<String> = []
		/// Whether an object of an unknown type may lead to it.
		private let acceptsUnknown: Bool

		init?(_ item: Item, path: String, in hierarchy: PHPCallHierarchy) {
			guard item.kind != .file, let text = hierarchy.read(path) else { return nil }
			var finder = hierarchy.finder(path, PHPReading(path, text, index: hierarchy.index))
			guard let (symbol, owner) = finder.current(item) else { return nil }
			name = item.name.lowercased()
			exact = .init(path: path, start: symbol.nameRange.lowerBound)
			let isConstructor = item.kind == .method && name == PHPCallHierarchy.constructor
			let isPrivate = symbol.modifiers.contains(.private)
			acceptsUnknown = item.kind == .method && !isConstructor && !isPrivate
			guard isConstructor else {
				needles = [Array(item.name.utf8)]
				guard acceptsUnknown, let owner else { return }
				var level = [owner]
				var seen: Set<String> = [owner.name.lowercased()]
				while !level.isEmpty, seen.count <= PHPDefinition.maxTypes {
					let names = level.flatMap { $0.traits + $0.extends + $0.implements }.filter { seen.insert($0.lowercased()).inserted }
					let types = finder.lookup(names)
					for type in types {
						ancestors.insert(type.symbol.name.lowercased())
						for member in type.symbol.members where member.kind == .method && member.name.lowercased() == name
							&& !member.modifiers.contains(.private) {
							overridden.insert(.init(path: type.path, start: member.nameRange.lowerBound))
						}
					}
					level = types.map(\.symbol)
				}
				return
			}
			needles = ([PHPCallHierarchy.constructor] + hierarchy.constructed(by: owner)).map { Array($0.utf8) }
		}

		/// Whether the call surely leads here, nil when it leads elsewhere.
		func isCalled(by call: PHPDefinition.Call) -> Bool? {
			let targets = call.declarations.map { PHPUsages.Target(path: $0.path, start: $0.symbol.nameRange.lowerBound) }
			if targets.contains(exact) { return targets.allSatisfy { $0 == exact } }
			if call.isVirtual, !overridden.isDisjoint(with: targets),
			   call.types.contains(where: { ancestors.contains($0.lowercased()) }) { return false }
			return acceptsUnknown && call.hasUnknownObject ? false : nil
		}
	}

	/// Short names of the classes `new` creates through the constructor of `owner`: its own and those
	/// of the descendants without a constructor.
	private func constructed(by owner: PHPSymbol?) -> [String] {
		guard let owner else { return [] }
		var children: [String: [PHPSymbol]] = [:]
		for symbol in index.allSymbols().values.joined() where PHPTypeHierarchy.isType(symbol.kind) {
			for parent in PHPTypeHierarchy.parents(of: symbol) { children[parent.lowercased(), default: []].append(symbol) }
		}
		var names = [owner.name]
		var seen: Set<String> = [owner.name.lowercased()]
		var next = 0
		while next < names.count {
			for child in children[names[next].lowercased()] ?? []
			where !child.members.contains(where: { $0.kind == .method && $0.name.lowercased() == Self.constructor })
				&& seen.insert(child.name.lowercased()).inserted {
				names.append(child.name)
			}
			next += 1
		}
		return names.map(PHPDefinition.short)
	}

	// MARK: Callees

	/// What `item` calls, in the order of the first call.
	public func callees(of item: Item) -> [Item] {
		guard item.kind != .file, let path = item.path, !PHPReading.isNEON(path), !PHPReading.isLatte(path),
		      let text = read(path) else { return [] }
		var finder = finder(path, PHPReading(path, text, index: index))
		guard let (symbol, _) = finder.current(item), let node = finder.callable(namedAt: symbol.nameRange.lowerBound) else { return [] }
		finder.scope = PHPNameScope()
		finder.readScope(before: Int(finder.tree.nodes[node].firstToken))
		var result: [Item] = []
		var places: [String: Int] = [:]
		var calls: [PHPDefinition.Call] = []
		finder.eachCall(under: node, named: nil) { calls.append($1) }
		for call in calls.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
			var items = call.declarations.compactMap { self.item($0, finder: finder) }
			if items.isEmpty {
				// A class without a constructor runs nothing.
				if call.isNew { continue }
				items = [Item(kind: call.isMember ? .method : .function, name: call.name, type: nil, path: nil, nameRange: nil)]
			}
			for var item in items where result.count < Self.maxItems {
				item.isCertain = !call.hasUnknownObject && items.count == 1
				if let known = places[item.key] {
					result[known].calls.append(call.range)
					result[known].isCertain = result[known].isCertain || item.isCertain
				} else {
					item.calls = [call.range]
					places[item.key] = result.count
					result.append(item)
				}
			}
		}
		return result
	}

	// MARK: Files

	private func finder(_ path: String, _ reading: PHPReading, parsed: [String: [PHPSymbol]] = [:]) -> PHPDefinition {
		var finder = PHPDefinition(index: index, path: path, unsaved: read, tree: PHPParser.parse(reading.source))
		finder.parsed = parsed
		finder.parsed[path] = PHPSymbolCollector.symbols(in: finder.tree)
		finder.bound = reading.latte?.bound ?? [:]
		(finder.followsTraitUsers, finder.needsAllTraitUsers) = (true, true)
		return finder
	}

	private func item(_ declaration: PHPIndex.Declaration, finder: PHPDefinition) -> Item? {
		let symbol = declaration.symbol
		guard symbol.kind == .method else {
			return Item(kind: .function, name: PHPDefinition.short(symbol.name), type: PHPNameScope.space(of: symbol.name),
			            path: declaration.path, nameRange: symbol.nameRange)
		}
		let owner = (finder.parsed[declaration.path] ?? index.symbols(in: declaration.path)).first { type in
			type.members.contains { $0.kind == .method && $0.nameRange == symbol.nameRange }
		}
		return Item(kind: .method, name: symbol.name, type: owner?.name ?? "", path: declaration.path, nameRange: symbol.nameRange)
	}

	private static func fileName(_ path: String) -> String {
		path.lastIndex(of: "/").map { String(path[path.index(after: $0)...]) } ?? path
	}
}

nonisolated private extension PHPNameScope {
	/// The namespace of a fully qualified name, empty for the global one.
	static func space(of name: String) -> String {
		name.lastIndex(of: "\\").map { String(name[..<$0]) } ?? ""
	}
}

nonisolated private extension PHPDefinition {
	struct Call {
		/// As written, without a namespace.
		let name: String
		let range: Range<Int32>
		var declarations: [PHPIndex.Declaration] = []
		/// The classes of the object.
		var types: [String] = []
		var isMember = false
		var isNew = false
		/// Whether an override in a descendant may run instead.
		var isVirtual = false
		var hasUnknownObject = false
	}

	/// Visits the calls under `root` whose name is `wanted` (lowercase), nil for all. Functions and
	/// methods declared inside belong to themselves and are left out when `root` is not the file.
	/// `chain` and `scope` are those of the call during the visit.
	mutating func eachCall(under root: Int, named wanted: String?, _ visit: (inout PHPDefinition, Call) -> Void) {
		var names: Set<String>? = wanted.map { [$0] }
		var stack = [root]
		while let node = stack.popLast() {
			let kind = tree.nodes[node].kind
			if root != 0, node != root, kind == .function || kind == .method { continue }
			scope.apply(node, of: tree)
			// `use function Lib\name as alias` makes the alias another name to look for.
			if kind == .useClause {
				let written = tree.children(of: node, .name)
				if written.count > 1, names?.contains(Self.short(tree.text(of: written[0])).lowercased()) == true {
					names?.insert(tree.text(of: written[1]).lowercased())
				}
			}
			if let call = call(node, kind, names) { visit(&self, call) }
			stack.append(contentsOf: tree.children(of: node).reversed())
		}
	}

	private mutating func call(_ node: Int, _ kind: PHPNodeKind, _ names: Set<String>?) -> Call? {
		guard [.call, .methodCall, .staticCall, .newExpression].contains(kind) else { return nil }
		let parts = tree.children(of: node)
		let isMember = kind == .methodCall || kind == .staticCall
		guard parts.count > (isMember ? 1 : 0) else { return nil }
		let written = parts[isMember ? 1 : 0]
		guard tree.nodes[written].kind == .name else { return nil }
		let token = Int(tree.nodes[written].firstToken)
		let last = lastName(of: tree.tokens[token])
		let name = kind == .newExpression ? "__construct" : last.name.lowercased()
		guard names?.contains(name) != false else { return nil }
		locate(token)
		budget = 500
		var call = Call(name: last.name, range: last.range)
		switch kind {
		case .call:
			if PHPInspection.constructs.contains(name) { return nil }
			call.declarations = functions(tree.text(of: written))
		case .newExpression:
			call.isNew = true
			call.declarations = search(name, [.method], in: lookup(classNames(tree.text(of: written))))
		default:
			let receiver = receiver(of: node), types = receiver?.types ?? []
			call.isMember = true
			call.types = types.map(\.symbol.name)
			call.declarations = receiver.map { member(last.name, [.method], in: $0) } ?? []
			call.isVirtual = kind == .methodCall || tree.text(of: parts[0]).lowercased() == "static"
			call.hasUnknownObject = types.isEmpty && (kind == .methodCall || tree.nodes[parts[0]].kind != .name)
		}
		return call
	}

	/// The function or method around the located place. Closures belong to what is around them.
	mutating func enclosingCallable() -> PHPCallHierarchy.Item? {
		guard let at = chain.lastIndex(where: { [.function, .method].contains(tree.nodes[$0].kind) }),
		      let name = tree.child(chain[at], .name) else { return nil }
		let range = lastName(of: tree.tokens[Int(tree.nodes[name].firstToken)]).range
		guard tree.nodes[chain[at]].kind == .method else {
			return .init(kind: .function, name: tree.text(of: name), type: scope.namespace, path: path, nameRange: range)
		}
		let all = chain
		defer { chain = all }
		chain = Array(all[...at])
		return .init(kind: .method, name: tree.text(of: name), type: enclosingType()?.name ?? "", path: path, nameRange: range)
	}

	/// Where the function or method of an item is now: edits may have moved it since it was listed.
	mutating func current(_ item: PHPCallHierarchy.Item) -> (symbol: PHPSymbol, owner: PHPSymbol?)? {
		let symbols = parsed[path] ?? []
		func nearest<T>(_ found: [T], _ start: (T) -> Int32) -> T? {
			let old = item.nameRange?.lowerBound ?? 0
			return found.min { abs(start($0) - old) < abs(start($1) - old) }
		}
		if item.kind == .function {
			let full = (item.type.map { $0.isEmpty ? "" : $0 + "\\" } ?? "") + item.name
			return nearest(symbols.filter { $0.kind == .function && $0.name.lowercased() == full.lowercased() }) { $0.nameRange.lowerBound }
				.map { ($0, nil) }
		}
		if item.type?.isEmpty != false {
			// The methods of an anonymous class are known by their place only.
			guard let range = item.nameRange, let node = callable(namedAt: range.lowerBound) else { return nil }
			return (PHPSymbol(kind: .method, name: item.name, modifiers: tree.nodes[node].modifiers, nameRange: range, range: range), nil)
		}
		let methods = symbols.filter { $0.name.lowercased() == item.type?.lowercased() }.flatMap { type in
			type.members.filter { $0.kind == .method && $0.name.lowercased() == item.name.lowercased() }.map { ($0, type) }
		}
		return nearest(methods) { $0.0.nameRange.lowerBound }.map { ($0.0, $0.1) }
	}

	/// The function or method whose name starts at a byte.
	func callable(namedAt start: Int32) -> Int? {
		tree.nodes.indices.first { node in
			[.function, .method].contains(tree.nodes[node].kind)
				&& tree.child(node, .name).map { tree.tokens[Int(tree.nodes[$0].firstToken)].start } == start
		}
	}
}
