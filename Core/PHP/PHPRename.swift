/// Renames what a name refers to, in two steps: `prepare` finds every place once, `plan`
/// checks a new name against them. Only places that certainly mean the declaration change.
/// Doc comments, strings and (for parameters) named arguments are not rewritten.
nonisolated public struct PHPRename: Sendable {
	public enum Refusal: Error, Equatable {
		/// No name here, or one that is not declared anywhere.
		case unknown
		/// Declared by PHP, a package or a file outside the project.
		case outsideProject
		/// `__construct` and other names PHP gives a meaning.
		case reserved
		case invalidName
		case taken
	}

	public enum Kind: Equatable, Sendable {
		case variable, type, function, constant, method, property, classConstant
	}

	public struct Plan: Equatable, Sendable {
		/// The new name as written into the files, without a `$`.
		public let name: String
		/// Byte ranges to replace with it, by file.
		public let edits: [String: [Range<Int32>]]
		/// Files named after a renamed type: old path to new path.
		public let moves: [String: String]
	}

	public let kind: Kind
	/// The current name, without namespace and `$`.
	public let name: String
	/// Places to replace, by file.
	public let places: [String: [Range<Int32>]]
	/// Places with the same name that may or may not mean it. They stay as they are.
	public let uncertain: Int

	/// Names that would collide, lowercase where case does not matter.
	private let taken: Set<String>
	/// Fully qualified names of the renamed declarations (types, functions, constants).
	private let declared: [String]
	private let declarations: Set<PHPUsages.Target>
	private let files: Set<String>
	private let index: PHPIndex

	private static let ignoringCase: Set<Kind> = [.type, .function, .method]

	/// What can be renamed at the byte `offset` of `source`. `files` are the project's own,
	/// the only ones that change. `read` gives a file's current text.
	public static func prepare(at offset: Int, source: [UInt8], path: String, index: PHPIndex,
	                           files: [String], read: @escaping (String) -> [UInt8]?) throws -> PHPRename {
		let reading = PHPReading(path, source, index: index)
		var finder = PHPDefinition(index: index, path: path, unsaved: read, tree: PHPParser.parse(reading.source))
		finder.parsed[path] = PHPSymbolCollector.symbols(in: finder.tree)
		finder.bound = reading.latte?.bound ?? [:]
		(finder.followsTraitUsers, finder.needsAllTraitUsers) = (true, true)
		var found = reading.offsets(of: offset).lazy.map { finder.find(at: $0) }.first { !$0.isEmpty } ?? []
		let own = Set(files)
		let code = files.filter { !PHPReading.isNEON($0) && !PHPReading.isLatte($0) }
		if found.isEmpty {
			// Variables of a template are not renamed: their scopes are not followed.
			guard reading.isPHP, let local = finder.localScope(at: offset) else { throw Refusal.unknown }
			let usages = finder.localUsages(of: local)
			// The parameter of a constructor may be a property too.
			let starts = Set(usages.map { $0.range.lowerBound - 1 })
			found = (finder.parsed[path] ?? []).flatMap(\.members)
				.filter { $0.kind == .property && starts.contains($0.nameRange.lowerBound) }
				.map { PHPIndex.Declaration(path: path, symbol: $0) }
			if found.isEmpty {
				return try variable(local, usages, finder: finder, files: code, index: index, read: read)
			}
		}
		// A template variable that may mean more than the property.
		if found.contains(LatteCode.rebound) { throw Refusal.unknown }
		guard let first = found.first else { throw Refusal.unknown }
		let kind = Self.kind(of: first.symbol.kind)
		let name = PHPDefinition.short(first.symbol.name)
		if kind == .method, name.hasPrefix("__") { throw Refusal.reserved }
		guard found.allSatisfy({ own.contains($0.path) }) else { throw Refusal.outsideProject }

		var targets = Set(found.map { PHPUsages.Target(path: $0.path, start: $0.symbol.nameRange.lowerBound) })
		var taken: Set<String> = []
		let isMember = [.method, .property, .classConstant].contains(kind)
		if isMember {
			let family = Hierarchy(files: code, index: index, read: read)
			let isPrivate = found.allSatisfy { $0.symbol.modifiers.contains(.private) }
			taken = try family.expand(&targets, kind: kind, name: name, own: own, inherited: !isPrivate)
		}

		let lowered = name.lowercased()
		let wanted: Set<String> = [Self.ignoringCase.contains(kind) ? lowered : name]
		var parsed = finder.parsed
		var places: [String: [Range<Int32>]] = [:]
		var uncertain = 0
		for file in own.sorted() {
			guard let text = file == path ? source : read(file), PHPUsages.contains(text, Array(name.utf8))
			else { continue }
			let view = PHPReading(file, text, index: index)
			var other = PHPDefinition(index: index, path: file, unsaved: read, tree: PHPParser.parse(view.source))
			other.parsed = parsed
			other.parsed[file] = PHPSymbolCollector.symbols(in: other.tree)
			other.bound = view.latte?.bound ?? [:]
			(other.followsTraitUsers, other.needsAllTraitUsers) = (true, true)
			let matches = other.matches(of: targets, named: wanted, access: Self.accesses(kind))
			// Only places written in the file count.
			uncertain += view.original(matches.mixed.map(\.range)).count + matches.unknown
			if kind == .method { uncertain += view.names?.calls(of: name) ?? 0 }
			if kind == .type, found.contains(where: { !$0.symbol.name.contains("\\") }) {
				uncertain += view.names?.words(matching: name) ?? 0
			}
			var ranges = matches.sure.map(\.range)
			// Declarations the resolver does not see, e.g. in anonymous classes and doc tags.
			for target in targets where target.path == file {
				let start = Int(target.start)
				let dollar = start < text.count && text[start] == UInt8(ascii: "$") ? 1 : 0
				ranges.append(Int32(start + dollar)..<Int32(start + dollar + name.utf8.count))
				if kind == .property, let local = other.localScope(at: start) {
					ranges += other.localUsages(of: local).map(\.range)
					taken.formUnion(other.variables(in: local.owner))
				}
			}
			// Aliases of an import keep their name.
			ranges = ranges.filter { range in
				guard range.upperBound <= view.source.count else { return false }
				let written = String(decoding: view.source[Int(range.lowerBound)..<Int(range.upperBound)], as: UTF8.self)
				return Self.ignoringCase.contains(kind) ? written.lowercased() == lowered : written == name
			}
			if !ranges.isEmpty {
				places[file] = view.original(Array(Set(ranges)))
				if !isMember { taken.formUnion(other.importedNames()) }
				// A property may be a variable of the template too.
				if kind == .property, view.latte != nil { taken.formUnion(other.variables(in: 0)) }
			}
			parsed = other.parsed
		}
		return PHPRename(kind: kind, name: name, places: places, uncertain: uncertain, taken: taken,
		                 declared: isMember ? [] : found.map(\.symbol.name), declarations: targets, files: own, index: index)
	}

	private static func variable(_ local: PHPDefinition.LocalScope, _ usages: [PHPUsages.Usage], finder: PHPDefinition,
	                             files: [String], index: PHPIndex, read: (String) -> [UInt8]?) throws -> PHPRename {
		let name = String(local.variable.dropFirst())
		if superglobals.contains(name) { throw Refusal.reserved }
		// Calls that pass a parameter by its name are not followed.
		var uncertain = 0
		if finder.isParameter(local.variable, of: local.owner) {
			for file in files {
				guard let text = file == finder.path ? finder.tree.source : read(file),
				      PHPUsages.contains(text, Array(name.utf8)) else { continue }
				uncertain += PHPParser.parse(text).labels(name)
			}
		}
		return PHPRename(kind: .variable, name: name, places: [finder.path: usages.map(\.range)], uncertain: uncertain,
		                 taken: finder.variables(in: local.owner), declared: [], declarations: [], files: Set(files), index: index)
	}

	/// The changes for `newName`. Throws when it cannot be used.
	public func plan(to newName: String) throws -> Plan {
		var new = newName
		if kind == .variable || kind == .property, new.hasPrefix("$") { new.removeFirst() }
		guard Self.isIdentifier(new) else { throw Refusal.invalidName }
		let lowered = new.lowercased()
		switch kind {
		case .variable:
			if Self.superglobals.contains(new) { throw Refusal.reserved }
		case .type:
			if Self.keywords.contains(lowered) || Self.typeNames.contains(lowered) { throw Refusal.invalidName }
		case .function, .constant:
			if Self.keywords.contains(lowered) { throw Refusal.invalidName }
		case .method:
			if new.hasPrefix("__") { throw Refusal.reserved }
		case .classConstant:
			if lowered == "class" { throw Refusal.invalidName }
		case .property: break
		}
		let ignoresCase = Self.ignoringCase.contains(kind)
		// A change of case only collides with itself.
		if !(ignoresCase && lowered == name.lowercased()) {
			// Imports ignore case for every kind that has them, constants aside.
			if new != name, taken.contains(ignoresCase ? lowered : new) { throw Refusal.taken }
			let space: PHPIndex.Space = kind == .function ? .function : kind == .constant ? .constant : .type
			for full in declared {
				let namespace = full.lastIndex(of: "\\").map { String(full[...$0]) } ?? ""
				let others = index.declarations(of: namespace + new, in: space)
				if others.contains(where: { !declarations.contains(.init(path: $0.path, start: $0.symbol.nameRange.lowerBound)) }) {
					throw Refusal.taken
				}
			}
		}
		var moves: [String: String] = [:]
		if kind == .type, new != name {
			for declaration in declarations {
				let path = declaration.path
				guard path == name + ".php" || path.hasSuffix("/" + name + ".php") else { continue }
				let target = String(path.dropLast(name.utf8.count + 4)) + new + ".php"
				if files.contains(target) { throw Refusal.taken }
				moves[path] = target
			}
		}
		return Plan(name: new, edits: new == name ? [:] : places, moves: moves)
	}

	static func kind(of symbol: PHPSymbol.Kind) -> Kind {
		switch symbol {
		case .classType, .interfaceType, .traitType, .enumType: .type
		case .function: .function
		case .constant: .constant
		case .method: .method
		case .property: .property
		case .classConstant, .enumCase: .classConstant
		}
	}

	/// The nodes that access a member of this kind.
	static func accesses(_ kind: Kind) -> Set<PHPNodeKind> {
		switch kind {
		case .method: [.methodCall, .staticCall]
		case .property: [.propertyFetch, .staticPropertyFetch]
		case .classConstant: [.classConstFetch]
		default: []
		}
	}

	static func isIdentifier(_ text: String) -> Bool {
		func isStart(_ byte: UInt8) -> Bool {
			byte == UInt8(ascii: "_") || byte >= 0x80 || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte | 0x20)
		}
		guard let first = text.utf8.first, isStart(first) else { return false }
		return text.utf8.allSatisfy { isStart($0) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
	}

	private static let superglobals: Set<String> = [
		"this", "GLOBALS", "_SERVER", "_GET", "_POST", "_FILES", "_COOKIE", "_SESSION", "_REQUEST", "_ENV",
	]

	/// Not usable as the name of a type, function or constant.
	static let keywords: Set<String> = Set("""
	abstract and array as break callable case catch class clone const continue declare default die do echo else elseif
	empty enddeclare endfor endforeach endif endswitch endwhile enum eval exit extends final finally fn for foreach
	function global goto if implements include include_once instanceof insteadof interface isset list match namespace new
	or print private protected public readonly require require_once return static switch throw trait try unset use var
	while xor yield __halt_compiler
	""".split(whereSeparator: \.isWhitespace).map(String.init))

	static let typeNames: Set<String> = [
		"bool", "false", "float", "int", "iterable", "mixed", "never", "null", "object", "parent", "self", "string",
		"true", "void",
	]
}

/// The types of the project with what they inherit, for renaming members.
nonisolated struct Hierarchy {
	private typealias TypeEntry = (path: String, symbol: PHPSymbol)

	private var own: [TypeEntry] = []
	private let index: PHPIndex
	private var byName: [String: [TypeEntry]] = [:]

	init(files: [String], index: PHPIndex, read: (String) -> [UInt8]?) {
		self.index = index
		let types: Set<PHPSymbol.Kind> = [.classType, .interfaceType, .traitType, .enumType]
		for file in files.sorted() {
			guard let source = read(file) else { continue }
			let tree = PHPParser.parse(source)
			for symbol in PHPSymbolCollector.symbols(in: tree) where types.contains(symbol.kind) {
				own.append((file, symbol))
				byName[symbol.name.lowercased(), default: []].append((file, symbol))
			}
			var scope = PHPNameScope()
			var stack = [0]
			while let node = stack.popLast() {
				scope.apply(node, of: tree)
				if tree.nodes[node].kind == .anonymousClass {
					own.append((file, PHPSymbolCollector.anonymousClass(at: node, of: tree, scope: scope)))
				}
				stack.append(contentsOf: tree.children(of: node).reversed())
			}
		}
	}

	/// The type with its parents, interfaces and traits.
	private func closure(of type: TypeEntry) -> [TypeEntry] {
		var result = [type]
		var seen: Set<String> = [type.symbol.name.lowercased()]
		var next = 0
		while next < result.count, seen.count <= PHPDefinition.maxTypes {
			let symbol = result[next].symbol
			next += 1
			for name in symbol.traits + symbol.extends + symbol.implements where seen.insert(name.lowercased()).inserted {
				if let known = byName[name.lowercased()] {
					result += known
				} else {
					result += index.declarations(of: name, in: .type).map { ($0.path, $0.symbol) }
				}
			}
		}
		return result
	}

	/// The class a method of the named type returns, lowercase, nil when it is not one class.
	/// The type itself when the method is declared to return `static` or `self`.
	func returnClass(of method: String, in name: String) -> String? {
		let entries = byName[name.lowercased()] ?? index.declarations(of: name, in: .type).map { ($0.path, $0.symbol) }
		for entry in entries {
			for type in closure(of: entry) {
				guard let found = type.symbol.members.first(where: { $0.kind == .method && $0.name.lowercased() == method }) else { continue }
				// What a template stands for differs from call to call.
				if found.type.hasTemplates { return nil }
				let classes = found.type.classes
				if classes.count == 1, classes[0] != "static" { return classes[0].lowercased() }
				return classes.count == 1 || classes.isEmpty ? name.lowercased() : nil
			}
		}
		return nil
	}

	/// Whether the named type is an interface.
	func isInterface(_ name: String) -> Bool {
		(byName[name.lowercased()] ?? index.declarations(of: name, in: .type).map { ($0.path, $0.symbol) })
			.contains { $0.symbol.kind == .interfaceType }
	}

	/// Whether the named type is one of `classes` (lowercase) or has one of them among its parents, interfaces and traits.
	func derives(_ name: String, from classes: Set<String>) -> Bool {
		let entries = byName[name.lowercased()] ?? index.declarations(of: name, in: .type).map { ($0.path, $0.symbol) }
		return entries.contains { entry in closure(of: entry).contains { classes.contains($0.symbol.name.lowercased()) } }
	}

	/// Whether a type of the project extends, implements or uses the named one.
	func hasSubclass(_ name: String) -> Bool {
		let wanted = PHPDefinition.short(name).lowercased()
		return own.contains { type in
			PHPDefinition.short(type.symbol.name).lowercased() != wanted
				&& closure(of: type).dropFirst().contains { PHPDefinition.short($0.symbol.name).lowercased() == wanted }
		}
	}

	/// Adds the declarations that override or are overridden by `targets` (when `inherited`)
	/// and returns the member names already used in the types concerned.
	func expand(_ targets: inout Set<PHPUsages.Target>, kind: PHPRename.Kind, name: String,
	            own files: Set<String>, inherited: Bool) throws -> Set<String> {
		let kinds: Set<PHPSymbol.Kind> = kind == .method ? [.method]
			: kind == .property ? [.property] : [.classConstant, .enumCase]
		func same(_ other: String) -> Bool {
			kind == .method ? other.lowercased() == name.lowercased() : other == name
		}
		let closures = own.map { closure(of: $0) }
		var changed = true
		while inherited, changed {
			changed = false
			for types in closures {
				let matching = types.flatMap { type in
					type.symbol.members.filter { kinds.contains($0.kind) && same($0.name) }
						.map { (target: PHPUsages.Target(path: type.path, start: $0.nameRange.lowerBound), member: $0) }
				}
				guard matching.contains(where: { targets.contains($0.target) }) else { continue }
				for found in matching where !found.member.modifiers.contains(.private) && !targets.contains(found.target) {
					guard files.contains(found.target.path) else { throw PHPRename.Refusal.outsideProject }
					targets.insert(found.target)
					changed = true
				}
			}
		}
		var taken: Set<String> = []
		for types in closures {
			let members = types.flatMap { type in type.symbol.members.map { (type.path, $0) } }
			guard members.contains(where: { targets.contains(.init(path: $0.0, start: $0.1.nameRange.lowerBound)) })
			else { continue }
			for (_, member) in members where kinds.contains(member.kind) {
				taken.insert(kind == .method ? member.name.lowercased() : member.name)
			}
		}
		return taken
	}
}

nonisolated private extension PHPDefinition {
	/// Whether the function declares the variable as a parameter.
	func isParameter(_ variable: String, of function: Int) -> Bool {
		guard let list = tree.child(function, .parameterList) else { return false }
		return tree.children(of: list, .parameter).contains { tree.child($0, .variable).map { tree.text(of: $0) } == variable }
	}

	/// Names of all variables written inside `owner`, without `$`.
	func variables(in owner: Int) -> Set<String> {
		var result: Set<String> = []
		var stack = [owner]
		while let node = stack.popLast() {
			if tree.nodes[node].kind == .variable { result.insert(String(tree.text(of: node).dropFirst())) }
			stack.append(contentsOf: tree.children(of: node))
		}
		return result
	}

	/// Names the imports of this file bind, as written and lowercase.
	func importedNames() -> Set<String> {
		var result: Set<String> = []
		var stack = [0]
		while let node = stack.popLast() {
			if tree.nodes[node].kind == .useClause, tree.children(of: node, .useClause).isEmpty,
			   let last = tree.children(of: node, .name).last {
				let name = PHPDefinition.short(tree.text(of: last))
				result.formUnion([name, name.lowercased()])
			}
			stack.append(contentsOf: tree.children(of: node))
		}
		return result
	}
}

nonisolated private extension PHPSyntaxTree {
	/// How many arguments are labelled `name:`.
	func labels(_ name: String) -> Int {
		nodes.indices.filter { node in
			guard nodes[node].kind == .argument else { return false }
			let parts = children(of: node)
			return parts.count > 1 && nodes[parts[0]].kind == .name && text(of: parts[0]) == name
		}.count
	}
}
