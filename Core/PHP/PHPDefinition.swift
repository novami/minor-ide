/// Finds what the name at a place of a PHP file refers to. Members are found where the
/// class is written in the code or follows from types (see `PHPInference.swift`).
nonisolated public struct PHPDefinition {
	/// Longest chain of parents, interfaces and traits searched for a member.
	static let maxTypes = 200

	let index: PHPIndex
	/// The file asked about, as listed in the index.
	let path: String
	/// Text that differs from what is indexed, nil for files unchanged on disk.
	let unsaved: (String) -> [UInt8]?
	let tree: PHPSyntaxTree
	var scope = PHPNameScope()
	/// Nodes around the name, from the root down to the name itself.
	var chain: [Int] = []
	var parsed: [String: [PHPSymbol]] = [:]
	/// Variables that stand for a declared property, as in a template with a `{templateType}`.
	var bound: [String: [PHPIndex.Declaration]] = [:]
	/// The types of variables that come from other code, as those a presenter gives to a template.
	var given: [String: PHPType] = [:]
	/// Expressions that may still be typed. Bounds code whose types branch again and again.
	var budget = 500
	/// Whether `$this` in a trait also has the members of the classes that use it.
	var followsTraitUsers = false
	/// For searches and changes of the code: a trait with more users than are looked at stays unknown, instead of only the first being seen.
	var needsAllTraitUsers = false
	private static let shownTraitUsers = 10
	private static let maxTraitUsers = 50
	/// The tables of the open connection, for the columns of rows. Also only for completion and navigation.
	var database: PHPDatabase?
	private var traitUsers: [String: [(path: String, symbol: PHPSymbol)]] = [:]
	/// Calls of the own methods in the file, by their lowercase names. Filled in on first use.
	var ownCalls: [String: [Int]]?
	/// Values being typed, a loop may lead from one back to itself.
	var typing: Set<Int> = []
	/// The parent of every node, filled in when the flow of variables is followed.
	var parents: [Int32] = []
	/// Expressions whose class the code asks about, filled in with `parents`.
	var asked: Set<String> = []
	/// Where the code gives values to properties and elements, by what is written there.
	var assigned: [String: [Int]] = [:]
	/// Templates and aliases in effect inside a class or function, by its node.
	var templates: [Int: (names: [String: PHPType], bounds: [String: PHPType])] = [:]

	/// Written out: Swift before 6.4 makes the implicit one private because of the private property.
	init(index: PHPIndex, path: String, unsaved: @escaping (String) -> [UInt8]?, tree: PHPSyntaxTree) {
		self.index = index
		self.path = path
		self.unsaved = unsaved
		self.tree = tree
	}

	/// Declarations of the name at the byte `offset` of `source`. Empty when unknown.
	static func find(at offset: Int, source: [UInt8], path: String, index: PHPIndex, database: PHPDatabase? = nil,
	                 unsaved: @escaping (String) -> [UInt8]? = { _ in nil }) -> [PHPIndex.Declaration] {
		var finder = PHPDefinition(index: index, path: path, unsaved: unsaved, tree: PHPParser.parse(source))
		finder.followsTraitUsers = true
		finder.database = database
		finder.parsed[path] = PHPSymbolCollector.symbols(in: finder.tree)
		return finder.find(at: offset)
	}

	mutating func find(at offset: Int) -> [PHPIndex.Declaration] {
		let named: Set<PHPTokenKind> = [.ident, .name, .variable]
		guard let offset = Int32(exactly: offset) else { return [] }
		// The caret may also sit right after the name.
		guard let token = tree.tokens.firstIndex(where: { named.contains($0.kind) && $0.start <= offset && offset < $0.end })
			?? tree.tokens.firstIndex(where: { named.contains($0.kind) && $0.end == offset }) else { return [] }
		readScope(before: token)
		return resolve(token: token)
	}

	/// Declarations of the name `token`. `scope` must be the one in effect there.
	mutating func resolve(token: Int) -> [PHPIndex.Declaration] {
		locate(token)
		guard let node = chain.last, chain.count > 1 else { return [] }
		let parent = chain[chain.count - 2]
		let text = tree.text(of: node)
		switch tree.nodes[node].kind {
		case .variable: return variable(node, in: parent, text)
		case .namedType: return classes(text)
		case .name: return name(node, in: parent, text, token: token)
		case .traitAdaptation: return adapted(token, in: node, of: parent)
		default: return []
		}
	}

	/// Fills `chain` with the nodes covering `token`.
	mutating func locate(_ token: Int) {
		var current = 0
		chain = [0]
		while let next = tree.children(of: current).first(where: {
			tree.nodes[$0].firstToken <= Int32(token) && Int32(token) < tree.nodes[$0].endToken
		}) {
			chain.append(next)
			current = next
		}
	}

	mutating func readScope(before token: Int) {
		var stack = [0]
		while let node = stack.popLast() {
			guard tree.nodes[node].firstToken <= Int32(token) else { continue }
			scope.apply(node, of: tree)
			stack.append(contentsOf: tree.children(of: node).reversed())
		}
	}

	// MARK: Names

	/// A name without its namespace.
	static func short(_ name: String) -> String {
		name.lastIndex(of: "\\").map { String(name[name.index(after: $0)...]) } ?? name
	}

	private mutating func name(_ node: Int, in parent: Int, _ text: String, token: Int) -> [PHPIndex.Declaration] {
		let isFirst = tree.children(of: parent).first == node
		switch tree.nodes[parent].kind {
		case .newExpression, .extendsClause, .implementsClause, .traitUse, .attribute:
			return classes(text)
		case .staticCall:
			return isFirst ? classes(text) : member(text, [.method], of: parent)
		case .classConstFetch:
			if isFirst { return classes(text) }
			// `Foo::class` is the class itself.
			if text.lowercased() == "class" { return tree.children(of: parent).first.map { classes(tree.text(of: $0)) } ?? [] }
			return member(text, [.classConstant, .enumCase], of: parent)
		case .staticPropertyFetch:
			return isFirst ? classes(text) : []
		case .methodCall:
			return isFirst ? constant(text) : member(text, [.method], of: parent)
		case .propertyFetch:
			return isFirst ? constant(text) : member(text, [.property], of: parent)
		case .call:
			return isFirst ? functions(text) : constant(text)
		case .classDeclaration, .interfaceDeclaration, .traitDeclaration, .enumDeclaration, .function, .method,
		     .constElement, .enumCase:
			// The first name is the declared one, a constant's value may be another constant.
			return tree.child(parent, .name) == node ? declaration(at: node) : constant(text)
		case .useClause:
			return imported(node, in: parent)
		case .argument:
			// `name: value` labels a parameter.
			return isFirst && tree.children(of: parent).count > 1 ? [] : constant(text)
		case .namespace, .goto, .label, .traitAdaptation, .propertyHook, .declare:
			return []
		default:
			return previousWord(token) == "instanceof" ? classes(text) : constant(text)
		}
	}

	/// `log as other;`, `Logs::log as private;` and `Logs::log insteadof Other;`.
	private mutating func adapted(_ token: Int, in node: Int, of use: Int) -> [PHPIndex.Declaration] {
		let own = (Int(tree.nodes[node].firstToken)..<Int(tree.nodes[node].endToken)).filter { !tree.tokens[$0].isTrivia }
		func text(_ at: Int) -> String { own.indices.contains(at) ? tree.text(of: tree.tokens[own[at]]) : "" }
		guard let at = own.firstIndex(of: token) else { return [] }
		if text(at + 1) == "::" || own[..<at].contains(where: { tree.text(of: tree.tokens[$0]).lowercased() == "insteadof" }) { return classes(text(at)) }
		let isQualified = at == 2 && text(1) == "::"
		guard at == 0 || isQualified else { return [] }
		let traits = isQualified ? [text(0)] : tree.children(of: use, .name).map { tree.text(of: $0) }
		return search(text(at), [.method], in: lookup(traits.flatMap { classNames($0) }))
	}

	private mutating func variable(_ node: Int, in parent: Int, _ text: String) -> [PHPIndex.Declaration] {
		let name = String(text.dropFirst())
		switch tree.nodes[parent].kind {
		case .staticPropertyFetch where tree.children(of: parent).first != node:
			return member(name, [.property], of: parent)
		case .propertyElement, .parameter:
			// Declared properties, including promoted ones.
			return declaration(at: node)
		default:
			return bound[name] ?? []
		}
	}

	private mutating func classes(_ text: String) -> [PHPIndex.Declaration] {
		classNames(text).flatMap { declarations($0, in: .type) }
	}

	/// The classes `text` means here, `self`, `static` and `parent` included.
	mutating func classNames(_ text: String) -> [String] {
		switch text.lowercased() {
		case "self", "static": enclosingType().map { $0.name.isEmpty ? [] : [$0.name] } ?? []
		case "parent": enclosingType()?.extends ?? []
		default: [scope.resolveClass(text)]
		}
	}

	mutating func functions(_ text: String) -> [PHPIndex.Declaration] {
		first(scope.candidates(text, in: .function), in: .function)
	}

	private mutating func constant(_ text: String) -> [PHPIndex.Declaration] {
		if ["true", "false", "null"].contains(text.lowercased()) { return [] }
		return first(scope.candidates(text, in: .constant), in: .constant)
	}

	private mutating func first(_ names: [String], in space: PHPIndex.Space) -> [PHPIndex.Declaration] {
		for name in names {
			let found = declarations(name, in: space)
			if !found.isEmpty { return found }
		}
		return []
	}

	/// A name inside `use`: the imported class, function or constant, or the alias of it.
	private mutating func imported(_ node: Int, in clause: Int) -> [PHPIndex.Declaration] {
		guard let target = tree.child(clause, .name), chain.count > 2 else { return [] }
		var owner = chain[chain.count - 3]
		var prefix = ""
		var space: PHPIndex.Space?
		if tree.nodes[owner].kind == .useClause {
			prefix = tree.child(owner, .name).map { PHPNameScope.plain(tree.text(of: $0)) + "\\" } ?? ""
			space = PHPNameScope.importSpace(clause, of: tree, skipping: 0)
			guard chain.count > 3 else { return [] }
			owner = chain[chain.count - 4]
		}
		// The prefix of a group is only a namespace.
		if !tree.children(of: clause, .useClause).isEmpty { return [] }
		let full = prefix + PHPNameScope.plain(tree.text(of: target))
		return declarations(full, in: space ?? PHPNameScope.importSpace(owner, of: tree, skipping: 1) ?? .type)
	}

	func previousWord(_ token: Int) -> String {
		var i = token - 1
		while i >= 0, tree.tokens[i].isTrivia { i -= 1 }
		return i >= 0 ? tree.text(of: tree.tokens[i]).lowercased() : ""
	}

	// MARK: Members

	/// The type whose body surrounds the name.
	func enclosingType() -> PHPSymbol? {
		for node in chain.reversed() {
			switch tree.nodes[node].kind {
			case .anonymousClass:
				// Its arguments belong to the surrounding class.
				if let body = tree.child(node, .classBody), !chain.contains(body) { continue }
				return PHPSymbolCollector.anonymousClass(at: node, of: tree, scope: scope)
			case .classDeclaration, .interfaceDeclaration, .traitDeclaration, .enumDeclaration:
				guard let name = tree.child(node, .name) else { return nil }
				let start = tree.tokens[Int(tree.nodes[name].firstToken)].start
				return parsed[path]?.first { $0.nameRange.lowerBound == start }
			default: break
			}
		}
		return nil
	}

	/// The declaration whose name is `node`.
	private func declaration(at node: Int) -> [PHPIndex.Declaration] {
		let start = tree.tokens[Int(tree.nodes[node].firstToken)].start
		let all = (parsed[path] ?? []).flatMap { [$0] + $0.members }
		return all.filter { $0.nameRange.lowerBound == start }.map { PHPIndex.Declaration(path: path, symbol: $0) }
	}

	/// A member of the class written before `->` or `::` in the access `node`.
	private mutating func member(_ name: String, _ kinds: Set<PHPSymbol.Kind>,
	                             of node: Int) -> [PHPIndex.Declaration] {
		receiver(of: node).map { member(name, kinds, in: $0) } ?? []
	}

	/// A member of the classes of an access. Each class that uses a trait has its own.
	mutating func member(_ name: String, _ kinds: Set<PHPSymbol.Kind>, in receiver: Receiver) -> [PHPIndex.Declaration] {
		guard receiver.isShared, let own = receiver.types.first else { return search(name, kinds, in: receiver.types) }
		// What the trait declares wins over the parents of the class.
		let declares = { (type: PHPSymbol) in
			type.members.contains { kinds.contains($0.kind) && ($0.kind == .method ? $0.name.lowercased() == name.lowercased() : $0.name == name) }
		}
		if declares(own.symbol) { return search(name, kinds, in: receiver.types) }
		var result: [PHPIndex.Declaration] = []
		for type in receiver.types {
			for found in search(name, kinds, in: [type])
			where !result.contains(where: { $0.path == found.path && $0.symbol.nameRange == found.symbol.nameRange }) { result.append(found) }
		}
		return result
	}

	/// The classes written before `->` or `::`.
	struct Receiver {
		/// The classes with their arguments.
		var written = PHPType()
		var types: [(path: String, symbol: PHPSymbol)] = []
		/// `$this`, `self`, `static` or `parent`.
		var isRelative = false
		var isParent = false
		/// The types are a trait and the classes that use it, not one class.
		var isShared = false
	}

	/// What the access `node` is applied to, nil when `node` is no access.
	mutating func receiver(of node: Int, before use: Int? = nil, depth: Int = 0) -> Receiver? {
		let access = tree.nodes[node].kind
		let isInstance = access == .methodCall || access == .propertyFetch
		guard isInstance || [.staticCall, .classConstFetch, .staticPropertyFetch].contains(access),
		      var object = tree.children(of: node).first else { return nil }
		while tree.nodes[object].kind == .parenthesized, let inner = tree.children(of: object).first { object = inner }
		var result = Receiver()
		if isInstance, tree.text(of: object) == "$this" {
			// Also in anonymous classes, which have no name to look up.
			result.isRelative = true
			if let own = enclosingType() { result.types = [(path, own)] }
			result.written = PHPType(classes: result.types.map(\.symbol.name))
			result.addTraitUsers(from: &self)
		} else if !isInstance, tree.nodes[object].kind == .name {
			let written = tree.text(of: object)
			result.isRelative = ["self", "static", "parent"].contains(written.lowercased())
			result.isParent = written.lowercased() == "parent"
			if ["self", "static"].contains(written.lowercased()), let own = enclosingType() {
				result.types = [(path, own)]
			} else if result.isParent, let own = enclosingType(), own.kind == .traitType, followsTraitUsers {
				// The parents of the classes that use the trait.
				result.types = lookup(users(ofTrait: own.name).flatMap(\.symbol.extends))
			} else {
				result.types = lookup(classNames(written))
			}
			result.written = PHPType(classes: result.types.map(\.symbol.name))
			if !result.isParent, result.isRelative { result.addTraitUsers(from: &self) }
		} else {
			let use = use ?? Int(tree.nodes[node].firstToken)
			result.written = type(of: object, before: use, depth: depth)
			// `$class::create()` with the name of a class.
			if !isInstance { result.written.add(result.written.namedClasses) }
			result.types = lookup(result.written.classes)
		}
		return result
	}

	/// The classes that use the trait, directly or through other traits.
	fileprivate mutating func users(ofTrait name: String) -> [(path: String, symbol: PHPSymbol)] {
		if let known = traitUsers[name] { return known }
		var found = index.users(ofTrait: name, limit: needsAllTraitUsers ? Self.maxTraitUsers + 1 : Self.shownTraitUsers)
		if needsAllTraitUsers, found.count > Self.maxTraitUsers { found = [] }
		// With the places of the current text.
		found = found.flatMap { user in lookup([user.symbol.name]).filter { $0.path == user.path } }
		traitUsers[name] = found
		return found
	}

	mutating func lookup(_ names: [String]) -> [(path: String, symbol: PHPSymbol)] {
		names.flatMap { declarations($0, in: .type) }.map { ($0.path, $0.symbol) }
	}

	/// Breadth first: the type itself, then its traits, parents and interfaces.
	mutating func search(_ name: String, _ kinds: Set<PHPSymbol.Kind>,
	                     in start: [(path: String, symbol: PHPSymbol)]) -> [PHPIndex.Declaration] {
		let lowered = name.lowercased()
		var level = start
		var seen = Set(start.map { $0.symbol.name.lowercased() })
		while !level.isEmpty, seen.count <= Self.maxTypes {
			let found = level.flatMap { type in
				type.symbol.members.filter { member in
					// Only method names ignore case.
					// The length first: this runs over all members for every name asked about.
					kinds.contains(member.kind) && member.name.utf8.count == name.utf8.count && (member.kind == .method
						? member.name.lowercased() == lowered : member.name == name)
				}.map { PHPIndex.Declaration(path: type.path, symbol: $0) }
			}
			if !found.isEmpty { return found }
			let next = level.flatMap { $0.symbol.traits + $0.symbol.extends + $0.symbol.implements }
			level = lookup(next.filter { seen.insert($0.lowercased()).inserted })
		}
		return []
	}

	/// The names of all members of the kinds in the types, their traits, parents and interfaces.
	mutating func memberNames(_ kinds: Set<PHPSymbol.Kind>, in start: [(path: String, symbol: PHPSymbol)]) -> Set<String> {
		var names: Set<String> = []
		var level = start
		var seen = Set(start.map { $0.symbol.name.lowercased() })
		while !level.isEmpty, seen.count <= Self.maxTypes {
			for type in level { names.formUnion(type.symbol.members.filter { kinds.contains($0.kind) }.map(\.name)) }
			let next = level.flatMap { $0.symbol.traits + $0.symbol.extends + $0.symbol.implements }
			level = lookup(next.filter { seen.insert($0.lowercased()).inserted })
		}
		return names
	}

	// MARK: Index

	/// The index, with unsaved files read from their current text.
	private mutating func declarations(_ name: String, in space: PHPIndex.Space) -> [PHPIndex.Declaration] {
		let indexed = index.declarations(of: name, in: space)
		var paths = indexed.map(\.path)
		// The asked file may declare names the index does not know yet.
		paths.append(path)
		var result: [PHPIndex.Declaration] = []
		var done: Set<String> = []
		for file in paths.sorted() where done.insert(file).inserted {
			if parsed[file] == nil, let source = unsaved(file) {
				parsed[file] = PHPSymbolCollector.symbols(in: PHPParser.parse(source))
			}
			if let current = parsed[file] {
				result += current.filter { PHPIndex.declares($0, name, in: space) }
					.map { PHPIndex.Declaration(path: file, symbol: $0) }
			} else {
				result += indexed.filter { $0.path == file }
			}
		}
		return result
	}
}

nonisolated private extension PHPDefinition.Receiver {
	mutating func addTraitUsers(from finder: inout PHPDefinition) {
		guard finder.followsTraitUsers, let own = types.first?.symbol, own.kind == .traitType else { return }
		types += finder.users(ofTrait: own.name)
		isShared = types.count > 1
	}
}
