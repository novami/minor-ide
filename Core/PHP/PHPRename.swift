import Foundation
import Synchronization

/// A place that may belong to a rename. It changes only when the user says so.
nonisolated public struct PossiblePlace: Equatable, Sendable {
	public enum Reason: Sendable {
		/// Something else has the same name.
		case elsewhere
		/// A member of a value whose class is not known.
		case unknownType
		/// Written outside of a link, as in an array with a menu.
		case text
		case address
		/// The ID that a snippet or form has in the page.
		case snippet, form
		/// Made when the code runs, so there is nothing to change.
		case runTime
		/// All values of a form at once, as they go to a table with a column of the name.
		case values

		/// The other places are only shown.
		var isChangeable: Bool { self != .runTime && self != .values }
	}

	public let path: String
	public let range: Range<Int32>
	public let reason: Reason
}

/// A possible place with its new text, nil when there is nothing to put there.
nonisolated public struct PossibleChange: Equatable, Sendable {
	public let place: PossiblePlace
	public let text: String?
}

/// Renames what a name refers to, in two steps: `prepare` finds every place once, `plan`
/// checks a new name against them. Only places that certainly mean the declaration change.
/// Classes, members and parameters also change in the tags of doc comments, parameters in named arguments, also of NEON, and in
/// the same method of parents and descendants. Other text of comments and strings is not rewritten.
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
	/// Places with the same name that may or may not mean it.
	public let possible: [PossiblePlace]
	/// How many more there are that cannot be shown, as the same parameter of a method outside of the project.
	public let hidden: Int
	/// The files named after the type.
	var ownFiles: [String] { kind == .type ? Set(declarations.map(\.path)).filter { LatteNavigation.name($0) == name + ".php" }.sorted() : [] }
	/// All of them.
	public var uncertain: Int { possible.count + hidden }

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
				return try variable(local, usages, finder: finder, files: files, code: code, index: index) { $0 == path ? source : read($0) }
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
			taken = try family.expand(&targets, kind: kind, name: name, own: own)
		}

		let lowered = name.lowercased()
		let wanted: Set<String> = [Self.ignoringCase.contains(kind) ? lowered : name]
		var parsed = finder.parsed
		var places: [String: [Range<Int32>]] = [:]
		var possible: [PossiblePlace] = [], hidden = 0
		var promoted: [(owner: Int, finder: PHPDefinition)] = []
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
			possible += view.original(matches.mixed.map(\.range)).map { PossiblePlace(path: file, range: $0, reason: .elsewhere) }
			let unknown = view.original(matches.unknownNames)
			possible += unknown.map { PossiblePlace(path: file, range: $0, reason: .unknownType) }
			hidden += matches.unknown - unknown.count
			if kind == .method { possible += (view.names?.calls(of: name) ?? []).map { PossiblePlace(path: file, range: $0, reason: .unknownType) } }
			if kind == .type, found.contains(where: { !$0.symbol.name.contains("\\") }) {
				possible += (view.names?.words(matching: name) ?? []).map { PossiblePlace(path: file, range: $0, reason: .text) }
			}
			var ranges = (matches.sure + matches.documented).map(\.range)
			// Declarations the resolver does not see, e.g. in anonymous classes and doc tags.
			for target in targets where target.path == file {
				let start = Int(target.start)
				let dollar = start < text.count && text[start] == UInt8(ascii: "$") ? 1 : 0
				ranges.append(Int32(start + dollar)..<Int32(start + dollar + name.utf8.count))
				if kind == .property, let local = other.localScope(at: start) {
					ranges += (other.localUsages(of: local) + other.documentedParameter(local)).map(\.range)
					promoted.append((local.owner, other))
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
		// Who creates the object may name the parameter of a promoted property.
		for (owner, finder) in promoted where finder.tree.nodes[owner].kind == .method {
			let labels = Labels(name, of: [(owner, finder)], files: files, code: code, index: index) { $0 == path ? source : read($0) }
			possible += labels.possible
			hidden += labels.hidden
			places.merge(labels.places) { Array(Set($0 + $1)).sorted { $0.lowerBound < $1.lowerBound } }
		}
		return PHPRename(kind: kind, name: name, places: places, possible: Self.arranged(possible, besides: places), hidden: hidden, taken: taken,
		                 declared: isMember ? [] : found.map(\.symbol.name), declarations: targets, files: own, index: index)
	}

	private static func variable(_ local: PHPDefinition.LocalScope, _ usages: [PHPUsages.Usage], finder: PHPDefinition,
	                             files: [String], code: [String], index: PHPIndex, read: @escaping (String) -> [UInt8]?) throws -> PHPRename {
		let name = String(local.variable.dropFirst())
		if superglobals.contains(name) { throw Refusal.reserved }
		var possible: [PossiblePlace] = [], hidden = 0, places = [finder.path: usages.map(\.range)], taken = finder.variables(in: local.owner)
		if finder.isParameter(local.variable, of: local.owner) {
			let family = finder.family(of: local, files: files, code: code, read: read)
			for (owner, finder) in family.functions {
				let same = PHPDefinition.LocalScope(variable: local.variable, owner: owner)
				places[finder.path, default: []] += (finder.localUsages(of: same) + finder.documentedParameter(same)).map(\.range)
				taken.formUnion(finder.variables(in: owner))
			}
			let labels = Labels(name, of: family.functions, files: files, code: code, index: index, read: read)
			(possible, hidden) = (labels.possible, labels.hidden)
			// One outside of the project keeps its name, and so do the calls that may lead there.
			if family.isOutside, !labels.places.isEmpty || !possible.isEmpty || hidden > 0 { hidden += 1 }
			places.merge(labels.places) { $0 + $1 }
		}
		// The edits go from the last one to the first.
		places = places.mapValues { Array(Set($0)).sorted { $0.lowerBound < $1.lowerBound } }
		return PHPRename(kind: .variable, name: name, places: places, possible: arranged(possible, besides: places), hidden: hidden,
		                 taken: taken, declared: [], declarations: [], files: Set(files), index: index)
	}

	/// Each place once, without those that change anyway, in the order of the files.
	private static func arranged(_ possible: [PossiblePlace], besides places: [String: [Range<Int32>]]) -> [PossiblePlace] {
		var seen = places.mapValues { Set($0.map(\.lowerBound)) }
		return possible.filter { seen[$0.path, default: []].insert($0.range.lowerBound).inserted }
			.sorted { ($0.path, $0.range.lowerBound) < ($1.path, $1.range.lowerBound) }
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
		// The whole project is parsed, on several processor cores.
		let sources = files.sorted().compactMap { file in read(file).map { (file: file, source: $0) } }
		let next = Mutex(0), found = Mutex<[Int: [PHPSymbol]]>([:])
		DispatchQueue.concurrentPerform(iterations: min(PHPIndexer.parsers, sources.count)) { _ in
			while true {
				let at = next.withLock { next in
					defer { next += 1 }
					return next
				}
				guard at < sources.count else { return }
				let types = Self.types(in: sources[at].source)
				if !types.isEmpty { found.withLock { $0[at] = types } }
			}
		}
		let types = found.withLock { $0 }
		for (at, one) in sources.enumerated() {
			for symbol in types[at] ?? [] {
				own.append((one.file, symbol))
				if !symbol.name.isEmpty { byName[symbol.name.lowercased(), default: []].append((one.file, symbol)) }
			}
		}
	}

	/// The types a file declares, then its anonymous classes.
	private static func types(in source: [UInt8]) -> [PHPSymbol] {
		let tree = PHPParser.parse(source), kinds: Set<PHPSymbol.Kind> = [.classType, .interfaceType, .traitType, .enumType]
		var result = PHPSymbolCollector.symbols(in: tree).filter { kinds.contains($0.kind) }
		guard tree.nodes.contains(where: { $0.kind == .anonymousClass }) else { return result }
		var scope = PHPNameScope(), stack = [0]
		while let node = stack.popLast() {
			scope.apply(node, of: tree)
			if tree.nodes[node].kind == .anonymousClass { result.append(PHPSymbolCollector.anonymousClass(at: node, of: tree, scope: scope)) }
			stack.append(contentsOf: tree.children(of: node).reversed())
		}
		return result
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

	/// Whether a private member of a type belongs to the first one of its closure: its own, or one of a trait it uses.
	private func holds(_ type: PHPSymbol, in types: [TypeEntry]) -> Bool {
		guard let first = types.first?.symbol else { return false }
		if first.nameRange == type.nameRange, first.name == type.name { return true }
		if first.traits.isEmpty { return false }
		var next = [first], seen: Set<String> = []
		while let one = next.popLast() {
			if one.nameRange == type.nameRange, one.name == type.name { return true }
			guard seen.insert(one.name.lowercased()).inserted else { continue }
			let names = Set(one.traits.map { $0.lowercased() })
			next += types.map(\.symbol).filter { names.contains($0.name.lowercased()) }
		}
		return false
	}

	/// Adds the declarations that override or are overridden by `targets`
	/// and returns the member names already used in the types concerned.
	func expand(_ targets: inout Set<PHPUsages.Target>, kind: PHPRename.Kind, name: String,
	            own files: Set<String>) throws -> Set<String> {
		let kinds: Set<PHPSymbol.Kind> = kind == .method ? [.method]
			: kind == .property ? [.property] : [.classConstant, .enumCase]
		func same(_ other: String) -> Bool {
			kind == .method ? other.lowercased() == name.lowercased() : other == name
		}
		let closures = own.map { closure(of: $0) }
		var changed = true
		while changed {
			changed = false
			for types in closures {
				let matching = types.flatMap { type in
					type.symbol.members.filter { kinds.contains($0.kind) && same($0.name) && (!$0.modifiers.contains(.private) || holds(type.symbol, in: types)) }
						.map { PHPUsages.Target(path: type.path, start: $0.nameRange.lowerBound) }
				}
				guard matching.contains(where: { targets.contains($0) }) else { continue }
				for found in matching where !targets.contains(found) {
					guard files.contains(found.path) else { throw PHPRename.Refusal.outsideProject }
					targets.insert(found)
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
	/// `@param` of the variable, when it is a parameter.
	func documentedParameter(_ local: LocalScope) -> [PHPUsages.Usage] {
		guard isParameter(local.variable, of: local.owner), let comment = tree.docComment(before: Int(tree.nodes[local.owner].firstToken)) else { return [] }
		let token = tree.tokens[comment], name = String(local.variable.dropFirst())
		return PHPDocComment(tree.text(of: token), records: true).places.parameters.filter { $0.name == name }.map {
			let start = token.start + Int32($0.offset)
			return .init(path: path, range: start..<start + Int32(name.utf8.count))
		}
	}

	/// The function with the parameter, and the same method of parents and descendants that have it at the same position
	/// under the same name. None of them when one is outside of the project.
	func family(of local: LocalScope, files: [String], code: [String],
	            read: @escaping (String) -> [UInt8]?) -> (functions: [(owner: Int, finder: PHPDefinition)], isOutside: Bool) {
		let own = [(owner: local.owner, finder: self)]
		guard tree.nodes[local.owner].kind == .method, !tree.nodes[local.owner].modifiers.contains(.private), let declared = tree.child(local.owner, .name),
		      let position = position(of: local.variable, in: local.owner) else { return (own, false) }
		let name = tree.text(of: declared), target = PHPUsages.Target(path: path, start: tree.tokens[Int(tree.nodes[declared].firstToken)].start)
		guard name.lowercased() != "__construct", mayBeInherited(name, target, files: code, read: read) else { return (own, false) }
		var targets: Set<PHPUsages.Target> = [target]
		do { _ = try Hierarchy(files: code, index: index, read: read).expand(&targets, kind: .method, name: name, own: Set(files)) } catch { return (own, true) }
		var result = own, finders = [path: self]
		for other in targets.sorted(by: { ($0.path, $0.start) < ($1.path, $1.start) }) where other != target {
			if finders[other.path] == nil, let source = read(other.path) {
				let tree = PHPParser.parse(source)
				finders[other.path] = PHPDefinition(index: index, path: other.path, unsaved: read, tree: tree)
				finders[other.path]?.parsed[other.path] = PHPSymbolCollector.symbols(in: tree)
			}
			guard var finder = finders[other.path], let token = finder.tree.tokens.firstIndex(where: { $0.start == other.start }) else { continue }
			finder.locate(token)
			guard let method = finder.chain.last, finder.chain.count > 1, finder.tree.nodes[method].kind == .name,
			      case let owner = finder.chain[finder.chain.count - 2], finder.tree.nodes[owner].kind == .method,
			      finder.position(of: local.variable, in: owner) == position else { continue }
			result.append((owner, finder))
		}
		return (result, false)
	}

	/// Whether another class may have the same method by inheritance. Only then the whole project is parsed.
	private func mayBeInherited(_ method: String, _ target: PHPUsages.Target, files: [String], read: (String) -> [UInt8]?) -> Bool {
		guard let type = parsed[path]?.first(where: { $0.members.contains { $0.nameRange.lowerBound == target.start } }) else { return true }
		let short = PHPDefinition.short(type.name), hasParents = !(type.extends + type.implements + type.traits).isEmpty
		if hasParents || index.hasHeirs(ofTypeNamed: short.lowercased()), index.declaresMethod(named: method.lowercased(), besides: [target]) { return true }
		// Nameless classes are not in the index.
		return files.contains { file in
			guard let text = file == path ? tree.source : read(file) else { return false }
			return [method, "new class"].allSatisfy { PHPUsages.contains(text, Array($0.utf8)) } && (hasParents || PHPUsages.contains(text, Array(short.utf8)))
		}
	}

	/// The place of the variable among the parameters.
	private func position(of variable: String, in function: Int) -> Int? {
		tree.child(function, .parameterList).flatMap { list in
			tree.children(of: list, .parameter).firstIndex { tree.child($0, .variable).map(tree.text(of:)) == variable }
		}
	}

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

/// The named arguments (`limit: 10`) of the calls of one function, or of one method in all classes that have it.
nonisolated private struct Labels {
	var places: [String: [Range<Int32>]] = [:]
	/// Of calls that may lead to it.
	var possible: [PossiblePlace] = []
	/// How many of them are not written as such in the file.
	var hidden = 0

	/// The first of the functions is the one asked about, each is in the file of its finder.
	init(_ name: String, of functions: [(owner: Int, finder: PHPDefinition)], files: [String], code: [String], index: PHPIndex, read: @escaping (String) -> [UInt8]?) {
		guard let (owner, finder) = functions.first else { return }
		let declared = finder.tree.child(owner, .name)
		let function = declared.map { finder.tree.text(of: $0) } ?? ""
		let targets = Set(functions.compactMap { owner, finder in
			finder.tree.child(owner, .name).map { PHPUsages.Target(path: finder.path, start: finder.tree.tokens[Int(finder.tree.nodes[$0].firstToken)].start) }
		})
		let services = NEONServices(files: files, read: read)
		var parsed = finder.parsed
		for file in Set(files).sorted() {
			guard let text = read(file), Self.mayLabel(Array(name.utf8), in: text) else { continue }
			if PHPReading.isNEON(file) {
				guard !targets.isEmpty else { continue }
				var arguments = NEONArguments(source: text, path: file, index: index, services: services, read: read)
				for label in arguments.labels(name) {
					let matching = label.called.count { targets.contains(.init(path: $0.path, start: $0.symbol.nameRange.lowerBound)) }
					if matching > 0, matching == label.called.count, !label.inParameters {
						places[file, default: []].append(label.range)
					} else if matching > 0 || label.called.isEmpty && label.name.lowercased() == function.lowercased() {
						possible.append(PossiblePlace(path: file, range: label.range, reason: label.called.isEmpty ? .unknownType : .elsewhere))
					}
				}
				continue
			}
			let view = PHPReading(file, text, index: index)
			let tree = PHPParser.parse(view.source), labels = tree.labels(name)
			guard !labels.isEmpty else { continue }
			var other = PHPDefinition(index: index, path: file, unsaved: read, tree: tree)
			other.parsed = parsed
			other.parsed[file] = PHPSymbolCollector.symbols(in: tree)
			other.bound = view.latte?.bound ?? [:]
			(other.followsTraitUsers, other.needsAllTraitUsers) = (true, true)
			var ranges: [Range<Int32>] = [], others: [(range: Range<Int32>, isKnown: Bool)] = []
			for (label, call) in labels {
				other.scope = PHPNameScope()
				other.budget = 500
				let called = other.called(by: call)
				var isKnown = false
				let matching = called.count { callable in
					switch callable {
					case .closure(let node, _):
						isKnown = true
						return node == owner && file == finder.path && targets.isEmpty
					case .declared(let found):
						isKnown = true
						return targets.contains(.init(path: found.path, start: found.symbol.nameRange.lowerBound))
					// Anything may be given there.
					case .documented, .property: return false
					}
				}
				let place = other.lastName(of: tree.tokens[Int(tree.nodes[label].firstToken)]).range
				if matching > 0, matching == called.count {
					ranges.append(place)
				} else if matching > 0 || !isKnown && Self.may(call, lead: function, in: tree) {
					others.append((place, isKnown))
				}
			}
			let original = view.original(ranges)
			hidden += ranges.count - original.count
			for other in others {
				if let range = view.original([other.range]).first { possible.append(PossiblePlace(path: file, range: range, reason: other.isKnown ? .elsewhere : .unknownType)) } else { hidden += 1 }
			}
			if !original.isEmpty { places[file] = original }
			parsed = other.parsed
		}
		if let target = targets.first, function.lowercased() == "__construct" { possible += Self.factories(passing: name, to: target, files: code, index: index, read: read) }
	}

	/// The parameters of interfaces with a `create($name)` of the class: a generated factory of Nette gives it to the parameter of the same name.
	private static func factories(passing name: String, to constructor: PHPUsages.Target, files: [String], index: PHPIndex, read: @escaping (String) -> [UInt8]?) -> [PossiblePlace] {
		var result: [PossiblePlace] = []
		for file in files {
			guard let text = read(file), PHPUsages.contains(text, Array("interface".utf8)), PHPUsages.contains(text, Array("create".utf8)),
			      PHPUsages.contains(text, Array(name.utf8)) else { continue }
			var finder = PHPDefinition(index: index, path: file, unsaved: read, tree: PHPParser.parse(text))
			finder.parsed[file] = PHPSymbolCollector.symbols(in: finder.tree)
			for type in finder.parsed[file] ?? [] where type.kind == .interfaceType {
				guard let create = type.members.first(where: { $0.kind == .method && $0.name.lowercased() == "create" }) else { continue }
				let made = finder.search("__construct", [.method], in: finder.lookup(create.type.certainClasses))
				guard made.contains(where: { constructor == .init(path: $0.path, start: $0.symbol.nameRange.lowerBound) }) else { continue }
				finder.locate(finder.tree.tokens.firstIndex { $0.start == create.nameRange.lowerBound } ?? 0)
				if let method = finder.chain.last(where: { finder.tree.nodes[$0].kind == .method }), finder.isParameter("$" + name, of: method) {
					result += finder.localUsages(of: .init(variable: "$" + name, owner: method)).map { PossiblePlace(path: file, range: $0.range, reason: .elsewhere) }
				}
			}
		}
		return result
	}

	/// Whether the text has the name with `:` after it (`=` or a quote in NEON), so that the other files need not be parsed.
	private static func mayLabel(_ name: [UInt8], in text: [UInt8]) -> Bool {
		guard let first = name.first else { return false }
		return text.withUnsafeBufferPointer { text in
			for start in text.indices where text[start] == first && start + name.count < text.count {
				guard start == 0 || !PHPCompletion.isWord(text[start - 1]), name.indices.allSatisfy({ text[start + $0] == name[$0] }) else { continue }
				var at = start + name.count
				while at < text.count, text[at].isASCIISpace { at += 1 }
				// A comment may stand between them.
				if at < text.count, ":/#=\"'".utf8.contains(text[at]) { return true }
			}
			return false
		}
	}

	/// Whether a call that leads nowhere known may be one of the function.
	private static func may(_ call: Int, lead function: String, in tree: PHPSyntaxTree) -> Bool {
		let parts = tree.children(of: call)
		let isMember = [.methodCall, .staticCall].contains(tree.nodes[call].kind)
		guard let callee = isMember ? parts.dropFirst().first : parts.first, tree.nodes[callee].kind == .name else { return true }
		return PHPDefinition.short(tree.text(of: callee)).lowercased() == function.lowercased()
	}
}

nonisolated private extension PHPSyntaxTree {
	/// The names in arguments labelled `name:` with their calls.
	func labels(_ name: String) -> [(label: Int, call: Int)] {
		var result: [(label: Int, call: Int)] = []
		for call in nodes.indices {
			guard let list = child(call, .argumentList) else { continue }
			for argument in children(of: list, .argument) {
				let parts = children(of: argument)
				if parts.count > 1, nodes[parts[0]].kind == .name, text(of: parts[0]) == name { result.append((parts[0], call)) }
			}
		}
		return result
	}
}
