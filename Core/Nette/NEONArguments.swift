/// The structure of a NEON file as far as it can be read: keys, values, brackets and blocks.
nonisolated struct NEONTree {
	struct Node {
		var parent: Int
		/// Tokens of the key and of the plain value or the name before `(`.
		var key: Int?
		var value: Int?
		var opening: UInt8?
		/// `Foo()::bar()`: called on the result of the node before it.
		var isChained = false
		var children: [Int] = []
	}

	private static let maxDepth = 100

	let source: [UInt8]
	private let tokens: [NEONParser.Token]
	/// The first one is the file.
	private(set) var nodes = [Node(parent: -1)]
	private var at = 0

	init(source: [UInt8]) {
		self.source = source
		tokens = NEONParser.tokens(of: source)
		block(in: 0, indent: 0, depth: 0)
	}

	/// The text of a key or a value without quotes.
	func text(_ token: Int?) -> String? {
		token.map { String(decoding: source[range(of: $0)], as: UTF8.self) }
	}

	func range(of token: Int) -> Range<Int> {
		let range = tokens[token].range
		return tokens[token].kind == .string && range.count > 1 ? range.lowerBound + 1..<range.upperBound - 1 : range
	}

	func isLiteral(_ token: Int) -> Bool { tokens[token].kind == .literal }

	private func isChar(_ token: Int, _ characters: String) -> Bool {
		guard token < tokens.count, case .char(let c) = tokens[token].kind else { return false }
		return characters.utf8.contains(c)
	}

	private func isText(_ token: Int) -> Bool { token < tokens.count && [.literal, .string].contains(tokens[token].kind) }

	private mutating func add(to parent: Int) -> Int {
		nodes.append(Node(parent: parent))
		nodes[parent].children.append(nodes.count - 1)
		return nodes.count - 1
	}

	/// The indentation of the next line that is not empty.
	private mutating func nextIndent() -> Int? {
		while at < tokens.count, tokens[at].kind == .newline { at += 1 }
		return at < tokens.count ? tokens[at].indent?.count ?? 0 : nil
	}

	/// Lines indented by `indent` or more. With `bullets` only the ones of a list.
	private mutating func block(in parent: Int, indent: Int, bullets: Bool = false, depth: Int) {
		while let own = nextIndent(), own >= indent, !bullets || own > indent || isChar(at, "-") {
			item(in: parent, indent: own, depth: depth)
		}
	}

	/// What begins at the current token of a block, with the lines below that belong to it.
	private mutating func item(in parent: Int, indent: Int, depth: Int) {
		guard depth < Self.maxDepth else { return at = tokens.count }
		let node = add(to: parent), start = at
		if isChar(at, "-") {
			at += 1
			if isText(at), isChar(at + 1, ":=") || isChar(at, "-") {
				// `- key: value` is a mapping indented by the bullet.
				let inner = indent + tokens[at].range.lowerBound - tokens[start].range.lowerBound
				item(in: node, indent: inner, depth: depth + 1)
				return block(in: node, indent: indent + 1, depth: depth + 1)
			}
		} else if isText(at), isChar(at + 1, ":=") {
			nodes[node].key = at
			at += 2
		}
		value(of: node, depth: depth)
		while at < tokens.count, tokens[at].kind != .newline { at += 1 }
		guard let next = nextIndent() else { return }
		if next > indent {
			block(in: node, indent: indent + 1, depth: depth + 1)
		} else if next == indent, isChar(at, "-"), nodes[node].key != nil, nodes[node].value == nil, nodes[node].opening == nil {
			block(in: node, indent: indent, bullets: true, depth: depth + 1)
		}
	}

	/// `text`, `Name(…)`, `[…]` or `{…}` at the current token.
	private mutating func value(of node: Int, depth: Int) {
		if isText(at) {
			nodes[node].value = at
			at += 1
		}
		guard isChar(at, "([{") else { return }
		brackets(of: node, depth: depth)
		while isText(at), isLiteral(at), isChar(at + 1, "(") {
			let next = add(to: nodes[node].parent)
			(nodes[next].value, nodes[next].isChained) = (at, true)
			at += 1
			brackets(of: next, depth: depth)
		}
	}

	private mutating func brackets(of node: Int, depth: Int) {
		guard depth < Self.maxDepth, case .char(let opening) = tokens[at].kind else { return at = tokens.count }
		nodes[node].opening = opening
		at += 1
		while at < tokens.count {
			if isChar(at, ")]}") { return at += 1 }
			if tokens[at].kind == .newline || isChar(at, ",") {
				at += 1
				continue
			}
			let item = add(to: node), start = at
			if isText(at), isChar(at + 1, ":=") {
				nodes[item].key = at
				at += 2
			}
			value(of: item, depth: depth + 1)
			// What is not NEON is skipped.
			if at == start { at += 1 }
		}
	}
}

/// The other NEON files of the project, where a service may be defined. Read when first asked for.
nonisolated final class NEONServices {
	private let files: [String]
	private let read: (String) -> [UInt8]?
	private lazy var trees: [(path: String, tree: NEONTree)] = files.compactMap { file in
		guard let source = read(file), PHPUsages.contains(source, Array("services".utf8)) else { return nil }
		return (file, NEONTree(source: source))
	}

	init(files: [String], read: @escaping (String) -> [UInt8]?) {
		self.files = files.filter(PHPReading.isNEON).sorted()
		self.read = read
	}

	func trees(besides path: String) -> [(path: String, tree: NEONTree)] { trees.filter { $0.path != path } }
}

/// What the named arguments of a NEON file belong to: `App\Mailer(from: …)`, `setup: [send(to: …)]`, `arguments: [from: …]`.
nonisolated struct NEONArguments {
	/// What is called, as far as the file tells.
	private enum Callee {
		case create(String)
		case method(String, of: String)
		case function(String)
		/// A method of an unknown class, nil when not even its name is known.
		case unknown(String?)
	}

	struct Label {
		let range: Range<Int32>
		/// Empty when it is not known.
		let called: [PHPIndex.Declaration]
		/// The short name of what is called, `__construct` of an unknown class only when nothing says which.
		let name: String
		/// Parameters hold arbitrary text, which may only look like a call.
		let inParameters: Bool
	}

	private static let creators: Set<String> = ["create", "factory", "class", "implement"]
	private static let maxServices = 5

	private let tree: NEONTree
	private var finder: PHPDefinition
	private let services: NEONServices

	init(source: [UInt8], path: String, index: PHPIndex, services: NEONServices, read: @escaping (String) -> [UInt8]?) {
		self.init(tree: NEONTree(source: source), finder: PHPDefinition(index: index, path: path, unsaved: read, tree: PHPParser.parse([])), services: services)
	}

	private init(tree: NEONTree, finder: PHPDefinition, services: NEONServices) {
		self.tree = tree
		self.finder = finder
		self.services = services
	}

	/// The arguments named `name`.
	mutating func labels(_ name: String) -> [Label] {
		var result: [Label] = []
		for node in tree.nodes.indices {
			guard let label = tree.nodes[node].key, tree.text(label) == name else { continue }
			let list = tree.nodes[node].parent, callee: Callee?
			if tree.nodes[list].opening == UInt8(ascii: "("), tree.nodes[list].value != nil {
				callee = self.callee(list, depth: 0)
			} else if key(of: list) == "arguments", tree.nodes[list].value == nil, isService(tree.nodes[list].parent) {
				callee = creator(of: tree.nodes[list].parent, depth: 0)
			} else {
				callee = nil
			}
			guard let callee else { continue }
			let range = tree.range(of: label)
			let (called, name) = declarations(callee)
			result.append(Label(range: Int32(range.lowerBound)..<Int32(range.upperBound), called: called, name: name, inParameters: section(of: node) == "parameters"))
		}
		return result
	}

	private func key(of node: Int) -> String? { tree.text(tree.nodes[node].key) }

	/// An argument of a call may be called `setup` or `arguments` too.
	private func isService(_ node: Int) -> Bool { node > 0 && tree.nodes[node].opening != UInt8(ascii: "(") }

	private func section(of node: Int) -> String? {
		var node = node
		while tree.nodes[node].parent > 0 { node = tree.nodes[node].parent }
		return key(of: node)
	}

	private mutating func declarations(_ callee: Callee) -> ([PHPIndex.Declaration], String) {
		switch callee {
		case .create(let type):
			let types = finder.lookup([type])
			return (finder.search("__construct", [.method], in: types), types.isEmpty ? PHPDefinition.short(type) : "__construct")
		case .method(let name, let type): return (finder.search(name, [.method], in: finder.lookup([type])), name)
		case .function(let name): return (finder.functions("\\" + name), PHPDefinition.short(name))
		case .unknown(let name): return ([], name ?? "__construct")
		}
	}

	/// What the value of the node calls.
	private mutating func callee(_ node: Int, depth: Int) -> Callee {
		guard let token = tree.nodes[node].value, let written = tree.text(token) else { return .unknown(nil) }
		let parts = written.components(separatedBy: "::")
		guard parts.count <= 2, let first = parts.first, let last = parts.last else { return .unknown(nil) }
		if tree.nodes[node].isChained {
			// Called on what the one before gives.
			let siblings = tree.nodes[tree.nodes[node].parent].children
			guard depth <= Self.maxServices, let at = siblings.firstIndex(of: node), at > 0 else { return .unknown(last) }
			return result(of: callee(siblings[at - 1], depth: depth + 1)).map { .method(last, of: $0) } ?? .unknown(last)
		}
		if parts.count == 2 {
			if first.isEmpty { return .function(PHPNameScope.plain(last)) }
			let owner = first == "@self" || first == "self" ? service(around: node).flatMap { type(of: $0, depth: depth) } : named(first, depth: depth)
			return owner.map { .method(last, of: $0) } ?? .unknown(last)
		}
		// Calls right in `setup` are methods of the service.
		let list = tree.nodes[node].parent
		if list > 0, key(of: list) == "setup", isService(tree.nodes[list].parent), tree.nodes[node].key == nil, !written.contains("\\") {
			return type(of: tree.nodes[list].parent, depth: depth).map { .method(written, of: $0) } ?? .unknown(written)
		}
		if first.hasPrefix("@") { return .unknown("__invoke") }
		return created(PHPNameScope.plain(first))
	}

	/// The class whose constructor gets the arguments. A generated factory passes them to what its `create` returns.
	private mutating func created(_ type: String) -> Callee {
		let types = finder.lookup([type])
		guard types.contains(where: { $0.symbol.kind == .interfaceType }) else { return .create(type) }
		return .create(returned(by: "create", of: type) ?? type)
	}

	/// What gets the `arguments` of a service.
	private mutating func creator(of service: Int, depth: Int) -> Callee {
		if tree.nodes[service].value != nil { return callee(service, depth: depth) }
		// `create` says more than the interface of a factory.
		let ways = tree.nodes[service].children.filter { key(of: $0).map(Self.creators.contains) == true && tree.nodes[$0].value != nil }
		if let way = ways.first(where: { key(of: $0) != "implement" }) ?? ways.first { return callee(way, depth: depth) }
		return type(of: service, depth: depth).map { created($0) } ?? .unknown(nil)
	}

	/// The class of a service, or the one a decorator is for.
	private mutating func type(of service: Int, depth: Int) -> String? {
		guard service > 0, depth <= Self.maxServices else { return nil }
		if tree.nodes[service].parent > 0, key(of: tree.nodes[service].parent) == "decorator" { return key(of: service).map(PHPNameScope.plain) }
		if tree.nodes[service].value == nil {
			if let typed = tree.nodes[service].children.first(where: { key(of: $0) == "type" }), let written = tree.text(tree.nodes[typed].value) {
				return named(written, depth: depth)
			}
			guard tree.nodes[service].children.contains(where: { key(of: $0).map(Self.creators.contains) == true && tree.nodes[$0].value != nil }) else {
				// Only changes a service of another file.
				return section(of: service) == "services" ? key(of: service).flatMap { elsewhere($0, depth: depth) } : nil
			}
		} else if let alias = tree.text(tree.nodes[service].value), alias.hasPrefix("@"), !alias.contains("::") {
			return named(alias, depth: depth)
		}
		return result(of: creator(of: service, depth: depth + 1))
	}

	private mutating func result(of callee: Callee) -> String? {
		switch callee {
		case .create(let type): return type
		case .method(let name, let type): return returned(by: name, of: type)
		default: return nil
		}
	}

	/// The class of a service of the other files, nil when they do not agree on one.
	private mutating func elsewhere(_ name: String, depth: Int) -> String? {
		guard depth < Self.maxServices else { return nil }
		var found: String?
		for (path, tree) in services.trees(besides: finder.path) {
			guard let service = Self.service(name, in: tree) else { continue }
			var other = NEONArguments(tree: tree, finder: PHPDefinition(index: finder.index, path: path, unsaved: finder.unsaved, tree: finder.tree), services: services)
			guard let type = other.type(of: service, depth: depth + 1) else { continue }
			if let found, found.lowercased() != type.lowercased() { return nil }
			found = type
		}
		return found
	}

	private static func service(_ name: String, in tree: NEONTree) -> Int? {
		guard let services = tree.nodes[0].children.first(where: { tree.text(tree.nodes[$0].key) == "services" }) else { return nil }
		return tree.nodes[services].children.first { tree.text(tree.nodes[$0].key) == name }
	}

	/// The service the node is written in.
	private func service(around node: Int) -> Int? {
		var node = node
		while tree.nodes[node].parent > 0 {
			if key(of: node) == "setup" { return tree.nodes[node].parent }
			node = tree.nodes[node].parent
		}
		return nil
	}

	/// The class of `App\Mailer`, `@App\Mailer` or of the service `@mailer`.
	private mutating func named(_ written: String, depth: Int) -> String? {
		guard written.hasPrefix("@"), !written.contains("\\") else { return PHPNameScope.plain(written.hasPrefix("@") ? String(written.dropFirst()) : written) }
		let name = String(written.dropFirst())
		guard let service = Self.service(name, in: tree) else { return elsewhere(name, depth: depth) }
		return type(of: service, depth: depth + 1)
	}

	private mutating func returned(by method: String, of type: String) -> String? {
		let classes = finder.search(method, [.method], in: finder.lookup([type])).first?.symbol.type.certainClasses ?? []
		guard classes.count == 1, let found = classes.first else { return nil }
		return ["static", "self"].contains(found.lowercased()) ? type : found
	}
}
