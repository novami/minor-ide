import Foundation

/// The services of a Nette application: those the compiled container lists, which knows also what
/// extensions add, and those written in NEON files. Both are only read, nothing runs.
nonisolated struct NetteServices: Sendable {
	struct Service: Equatable, Sendable {
		/// `mail.mailer`, a number for a service without a name.
		var name: String
		/// Fully qualified, nil when the configuration does not tell.
		var type: String?
		/// Where it is written, nil for one of an extension or a search.
		var place: Place?
		/// What the configuration gives to the constructor.
		var given = Given()

		/// Whether the name says something.
		var isNamed: Bool { !name.isEmpty && !name.allSatisfy(\.isNumber) }
	}

	struct Place: Equatable, Sendable {
		var path: String
		var range: Range<Int>
	}

	/// The arguments of a constructor that need no autowiring.
	struct Given: Equatable, Sendable {
		var positions: Set<Int> = []
		var names: Set<String> = []
		/// It is not known what is given.
		var isUnclear = false

		func covers(_ position: Int, _ name: String) -> Bool { isUnclear || positions.contains(position) || names.contains(name) }
	}

	private(set) var services: [Service] = []
	/// The names of services autowired for a type, by the type in lowercase. Nil without a compiled container.
	private(set) var wiring: [String: [String]]?
	/// Types that some service has, though it is not autowired for them.
	private var others: Set<String> = []
	/// When the container was compiled.
	private(set) var compiled: Date?
	/// Whether the configuration changed since then.
	private var isStale = false

	/// `container` is the source of the compiled one, `configs` are the NEON files.
	init(container: (source: [UInt8], date: Date)?, configs: [(path: String, source: [UInt8], date: Date?)], index: PHPIndex) {
		if let container {
			read(container.source)
			compiled = container.date
			isStale = configs.contains { $0.date.map { $0 > container.date } ?? true }
		}
		for config in configs {
			for definition in Self.definitions(in: config.source) {
				add(definition, in: config.path, index)
			}
		}
	}

	/// The service with the name.
	func service(named name: String) -> Service? { services.first { $0.name == name } }

	/// The folders of compiled containers that may belong to a configuration file.
	static func containerFolders(for config: String) -> [String] {
		var result: [String] = []
		var folder = config
		repeat {
			folder = folder.lastIndex(of: "/").map { String(folder[..<$0]) } ?? ""
			result += ["temp/cache", "temp", "var/cache", "var/temp/cache", "cache"].map { (folder.isEmpty ? "" : folder + "/") + $0 + "/nette.configurator" }
		} while !folder.isEmpty
		return result
	}

	// MARK: Compiled container

	private mutating func read(_ source: [UInt8]) {
		let tree = PHPParser.parse(source)
		guard let type = tree.nodes.indices.first(where: { tree.nodes[$0].kind == .classDeclaration }), let body = tree.child(type, .classBody) else { return }
		func text(_ node: Int) -> String {
			let text = tree.text(of: node)
			guard tree.nodes[node].kind == .literal, let quote = text.first, quote == "'" || quote == "\"" else { return text }
			return String(text.dropFirst().dropLast()).replacingOccurrences(of: "\\\\", with: "\\")
		}
		var wiring: [String: [String]] = [:]
		for member in tree.children(of: body) {
			switch tree.nodes[member].kind {
			case .property:
				guard let element = tree.child(member, .propertyElement), let name = tree.child(element, .variable), tree.text(of: name) == "$wiring",
				      let list = tree.child(element, .arrayLiteral) else { continue }
				for entry in tree.children(of: list) {
					let parts = tree.children(of: entry)
					guard parts.count == 2, tree.nodes[parts[1]].kind == .arrayLiteral else { continue }
					let type = text(parts[0]).lowercased()
					others.insert(type)
					// Lists by priority: autowired, with a low priority, not autowired.
					for (position, group) in tree.children(of: parts[1]).enumerated() {
						let pair = tree.children(of: group)
						guard let names = pair.last, pair.count > 1 ? tree.text(of: pair[0]) == "0" : position == 0 else { continue }
						wiring[type] = tree.children(of: names).compactMap { tree.children(of: $0).last.map(text) }
					}
				}
			case .method:
				guard let name = tree.child(member, .name).map({ tree.text(of: $0) }), name.hasPrefix("createService"),
				      let returned = tree.child(member, .returnType).flatMap({ tree.writtenType(of: $0).classes.first }) else { continue }
				let type = PHPNameScope.plain(returned)
				services.append(Service(name: Self.name(ofMethod: name), type: type, given: given(in: member, to: type, tree)))
			default: continue
			}
		}
		self.wiring = wiring
	}

	/// `createServiceMail__mailer` creates `mail.mailer`.
	private static func name(ofMethod method: String) -> String {
		let name = method.dropFirst("createService".count).replacingOccurrences(of: "__", with: ".")
		return name.prefix(1).lowercased() + name.dropFirst()
	}

	/// What the container passes to `new Type(…)` besides other services and plain values.
	private func given(in method: Int, to type: String, _ tree: PHPSyntaxTree) -> Given {
		var result = Given()
		var stack = [method]
		while let node = stack.popLast() {
			if tree.nodes[node].kind == .newExpression, let name = tree.child(node, .name), PHPNameScope.plain(tree.text(of: name)) == type {
				for (position, argument) in (tree.child(node, .argumentList).map { tree.children(of: $0) } ?? []).enumerated() {
					if tree.nodes[argument].kind == .argument {
						result.isUnclear = true
					} else if tree.nodes[argument].kind != .literal, !tree.text(of: argument).hasPrefix("$this->getService(") {
						result.positions.insert(position)
					}
				}
				return result
			}
			stack += tree.children(of: node).reversed()
		}
		return result
	}

	// MARK: NEON

	struct Definition: Equatable {
		/// Empty for one without a name.
		var name = ""
		var type: String?
		/// The method that creates it: `Factory::create`.
		var creator: String?
		var given = Given()
		var range = 0..<0
	}

	private mutating func add(_ definition: Definition, in path: String, _ index: PHPIndex) {
		var type = definition.type
		if let creator = definition.creator, let owner = type {
			// What the method returns, looked up in the class and its parents.
			var finder = PHPDefinition(index: index, path: path, unsaved: { _ in nil }, tree: PHPParser.parse([]))
			type = finder.search(creator, [.method], in: finder.lookup([owner])).first?.symbol.type.certainClasses.first
		}
		let place = Place(path: path, range: definition.range)
		let at = services.firstIndex { service in
			if !definition.name.isEmpty { return service.name == definition.name }
			return service.place == nil && !service.isNamed && service.type?.lowercased() == type?.lowercased() && type != nil
		}
		guard let at else {
			return services.append(Service(name: definition.name, type: type, place: place, given: definition.given))
		}
		services[at].place = place
		if services[at].type == nil { services[at].type = type }
		services[at].given = definition.given
	}

	/// The entries of the `services` section.
	static func definitions(in source: [UInt8]) -> [Definition] {
		let tokens = NEONParser.tokens(of: source)
		guard let start = tokens.indices.first(where: {
			tokens[$0].indent?.isEmpty == true && text(tokens[$0], source) == "services" && $0 + 1 < tokens.count && isChar(tokens[$0 + 1], ":")
		}) else { return [] }
		return entries(tokens[(start + 2)...], source).compactMap { key, value in
			var result = Definition()
			if let key {
				result.name = text(key, source)
				result.range = key.range
			}
			let inner = pairs(value, source)
			if inner.isEmpty {
				read(value, into: &result, source)
			} else {
				for (name, value) in inner {
					switch name {
					case "create", "factory", "class", "implement": read(value, into: &result, source)
					case "arguments": result.given.isUnclear = true
					default: break
					}
				}
				// `type` says more than what creates it.
				if let value = inner.first(where: { $0.key == "type" })?.value {
					var typed = Definition()
					read(value, into: &typed, source)
					if let type = typed.type { (result.type, result.creator) = (type, nil) }
				}
			}
			if key == nil, let first = value.first(where: { $0.kind == .literal || $0.kind == .string }) { result.range = first.range }
			// `alias: @other` is another name.
			return result.range.isEmpty || result.type == nil && value.first(where: { $0.kind != .newline }).map { text($0, source).hasPrefix("@") } == true ? nil : result
		}
	}

	private static func text(_ token: NEONParser.Token, _ source: [UInt8]) -> String {
		let text = String(decoding: source[token.range], as: UTF8.self)
		return token.kind == .string ? String(text.dropFirst().dropLast()) : text
	}

	private static func isChar(_ token: NEONParser.Token, _ character: Character) -> Bool {
		token.kind == .char(character.asciiValue ?? 0)
	}

	/// The items of a block: each begins on a line with the indentation of the first one.
	private static func entries(_ tokens: ArraySlice<NEONParser.Token>, _ source: [UInt8]) -> [(key: NEONParser.Token?, value: ArraySlice<NEONParser.Token>)] {
		guard let first = tokens.first(where: { $0.kind != .newline }), let indent = first.indent, isChar(first, "-") || !indent.isEmpty else { return [] }
		var starts: [Int] = [], end = tokens.endIndex
		for i in tokens.indices {
			guard let own = tokens[i].indent else { continue }
			if own.count < indent.count || own.count == indent.count && indent.isEmpty && !isChar(tokens[i], "-") {
				end = i
				break
			}
			if own.count == indent.count { starts.append(i) }
		}
		return starts.enumerated().map { number, start in
			let stop = number + 1 < starts.count ? starts[number + 1] : end
			if isChar(tokens[start], "-") { return (nil, tokens[(start + 1)..<stop]) }
			let isKeyed = start + 1 < stop && (isChar(tokens[start + 1], ":") || isChar(tokens[start + 1], "="))
			return isKeyed ? (tokens[start], tokens[(start + 2)..<stop]) : (nil, tokens[start..<stop])
		}
	}

	/// The keys of a service written as `{create: Foo}`, in a block below or after its bullet.
	private static func pairs(_ value: ArraySlice<NEONParser.Token>, _ source: [UInt8]) -> [(key: String, value: ArraySlice<NEONParser.Token>)] {
		guard let first = value.firstIndex(where: { $0.kind != .newline }) else { return [] }
		if isChar(value[first], "{") {
			var result: [(String, ArraySlice<NEONParser.Token>)] = []
			var depth = 0, start = first + 1
			for i in value[first...].indices {
				if case .char(let c) = value[i].kind {
					if "[({".utf8.contains(c) { depth += 1 }
					if "])}".utf8.contains(c) { depth -= 1 }
				}
				guard depth == 0 || depth == 1 && (isChar(value[i], ",") || value[i].kind == .newline) else { continue }
				if start + 1 < i, isChar(value[start + 1], ":") { result.append((text(value[start], source), value[(start + 2)..<i])) }
				start = i + 1
				if depth == 0 { break }
			}
			return result
		}
		// The first key may stand right after the bullet, without its own indentation.
		if value[first].indent == nil, first + 1 < value.endIndex, isChar(value[first + 1], ":") {
			let rest = value[(first + 2)...]
			let next = rest.firstIndex { $0.indent != nil } ?? rest.endIndex
			return [(text(value[first], source), rest[..<next])] + entries(rest[next...], source).compactMap { key, value in key.map { (text($0, source), value) } }
		}
		guard value[first].indent != nil else { return [] }
		return entries(value[first...], source).compactMap { key, value in key.map { (text($0, source), value) } }
	}

	/// `App\Foo(1, name: 2)`, `App\Factory::create` or `App\Foo`.
	private static func read(_ value: ArraySlice<NEONParser.Token>, into definition: inout Definition, _ source: [UInt8]) {
		guard let first = value.firstIndex(where: { $0.kind != .newline }), [.literal, .string].contains(value[first].kind) else { return }
		let parts = text(value[first], source).components(separatedBy: "::")
		let name = PHPNameScope.plain(parts[0])
		guard name.first?.isLetter == true, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "\\" }), parts.count < 3 else { return }
		definition.type = name
		definition.creator = parts.count == 2 ? parts[1] : nil
		guard first + 1 < value.endIndex, isChar(value[first + 1], "(") else { return }
		var depth = 0, position = 0, isStart = true
		for i in value[(first + 1)...].indices {
			let token = value[i]
			if case .char(let c) = token.kind {
				if "])}".utf8.contains(c) { depth -= 1 }
				if "[({".utf8.contains(c) { depth += 1 }
				if depth == 0 { return }
			}
			if depth == 1, isChar(token, ",") || token.kind == .newline {
				if !isStart { position += 1 }
				isStart = true
			} else if isStart, !(depth == 1 && isChar(token, "(")) {
				isStart = false
				if i + 1 < value.endIndex, isChar(value[i + 1], ":") || isChar(value[i + 1], "=") {
					definition.given.names.insert(text(token, source))
				} else if text(token, source) != "..." {
					definition.given.positions.insert(position)
				}
			}
		}
	}

	// MARK: Autowiring

	/// Services that constructors and `#[Inject]` properties of the file ask for and the container cannot give,
	/// or has more of. `modified` tells when a file of the index changed.
	func problems(in tree: PHPSyntaxTree, path: String, index: PHPIndex, modified: (String) -> Date?) -> [PHPInspection] {
		guard let wiring, let compiled else { return [] }
		var finder = PHPDefinition(index: index, path: path, unsaved: { _ in nil }, tree: tree)
		finder.parsed[path] = PHPSymbolCollector.symbols(in: tree)
		finder.readScope(before: tree.tokens.count)
		var result: [PHPInspection] = []
		for node in tree.nodes.indices where tree.nodes[node].kind == .classDeclaration && !tree.nodes[node].modifiers.contains(.abstract) {
			guard let name = tree.child(node, .name), let body = tree.child(node, .classBody) else { continue }
			let own = services.filter { $0.type?.lowercased() == finder.scope.qualified(tree.text(of: name)).lowercased() }
			guard !own.isEmpty else { continue }
			for (written, position, variable) in Self.wanted(in: body, tree) where !own.contains(where: { $0.given.covers(position, variable) }) {
				let types = tree.writtenType(of: written).resolved(in: finder.scope, owner: nil).classes
				guard types.count == 1, let type = types.first, let range = Self.namedType(of: written, tree) else { continue }
				let known = wiring[type.lowercased()] ?? []
				if known.count > 1, !isStale {
					result.append(PHPInspection(kind: .ambiguousService, name: PHPDefinition.short(type), range: range,
					                            detail: known.map(title).joined(separator: ", ")))
				} else if known.isEmpty, !others.contains(type.lowercased()), !provides(type, &finder),
				          // A class written after the container was compiled may be a new service.
				          finder.lookup([type]).allSatisfy({ found in modified(found.path).map { $0 <= compiled } ?? false }), !finder.lookup([type]).isEmpty {
					result.append(PHPInspection(kind: .missingService, name: PHPDefinition.short(type), range: range))
				}
			}
		}
		return result
	}

	/// A name or the class of a service without one.
	private func title(_ name: String) -> String {
		guard let service = service(named: name), !service.isNamed, let type = service.type else { return name }
		return PHPDefinition.short(type)
	}

	/// Whether any service is an instance of the type.
	private func provides(_ type: String, _ finder: inout PHPDefinition) -> Bool {
		let wanted = type.lowercased()
		return services.contains { service in
			guard let own = service.type else { return false }
			// Only what the container does not know yet has to be looked up.
			if own.lowercased() == wanted { return true }
			return service.place != nil && !others.contains(own.lowercased()) && finder.inherits(own, wanted)
		}
	}

	/// Parameters of the constructor and injected properties that need a service: the node with the type, the position and the name.
	private static func wanted(in body: Int, _ tree: PHPSyntaxTree) -> [(node: Int, position: Int, name: String)] {
		var result: [(Int, Int, String)] = []
		for member in tree.children(of: body) {
			switch tree.nodes[member].kind {
			case .method:
				guard tree.child(member, .name).map({ tree.text(of: $0).lowercased() }) == "__construct", let list = tree.child(member, .parameterList) else { continue }
				for (position, parameter) in tree.children(of: list, .parameter).enumerated() {
					guard let variable = tree.child(parameter, .variable), !tree.nodes[parameter].modifiers.contains(.variadic),
					      // One with a default can do without.
					      tree.children(of: parameter).last == variable || tree.nodes[tree.children(of: parameter).last ?? variable].kind == .propertyHook else { continue }
					result.append((parameter, position, String(tree.text(of: variable).dropFirst())))
				}
			case .property:
				let isInjected = tree.children(of: member, .attributeGroup).contains { group in
					tree.children(of: group, .attribute).contains { tree.child($0, .name).map { PHPDefinition.short(tree.text(of: $0)) } == "Inject" }
				} || tree.docComment(before: Int(tree.nodes[member].firstToken)).map { tree.text(of: tree.tokens[$0]).contains("@inject") } == true
				guard isInjected else { continue }
				for element in tree.children(of: member, .propertyElement) {
					if let variable = tree.child(element, .variable) { result.append((member, -1, String(tree.text(of: variable).dropFirst()))) }
				}
			default: continue
			}
		}
		return result
	}

	/// The place of the type when it is one name. `?Foo` can do without a service.
	private static func namedType(of node: Int, _ tree: PHPSyntaxTree) -> Range<Int>? {
		guard let type = tree.child(node, .namedType) else { return nil }
		let first = tree.tokens[Int(tree.nodes[type].firstToken)], last = tree.tokens[Int(tree.nodes[type].endToken) - 1]
		return Int(first.start)..<Int(last.end)
	}

	// MARK: Names

	/// The name of a service at a place of a NEON file (`@mailer`) or of PHP (`getService('mailer')`).
	static func name(at offset: Int, in source: [UInt8], isNEON: Bool) -> String? {
		if isNEON {
			guard let token = NEONParser.tokens(of: source).first(where: { $0.range.lowerBound <= offset && offset <= $0.range.upperBound && [.literal, .string].contains($0.kind) }) else { return nil }
			let text = text(token, source)
			guard text.hasPrefix("@"), !text.contains("\\") else { return nil }
			return String(text.dropFirst().components(separatedBy: "::")[0])
		}
		let tree = PHPParser.parse(source)
		guard let node = tree.nodes.indices.first(where: { node in
			tree.nodes[node].kind == .methodCall && tree.children(of: node).count > 2
				&& ["getservice", "hasservice", "createservice", "getservicetype"].contains(tree.text(of: tree.children(of: node)[1]).lowercased())
				&& tree.children(of: tree.children(of: node)[2]).first.map {
					let token = tree.tokens[Int(tree.nodes[$0].firstToken)]
					return token.kind == .string && Int(token.start) <= offset && offset <= Int(token.end)
				} == true
		}), let argument = tree.children(of: tree.children(of: node)[2]).first else { return nil }
		return String(tree.text(of: argument).dropFirst().dropLast())
	}
}

nonisolated extension PHPDefinition {
	/// Whether the class is or inherits the type, in lowercase.
	mutating func inherits(_ name: String, _ wanted: String) -> Bool {
		var level = lookup([name]), seen: Set<String> = [name.lowercased()]
		while !level.isEmpty, seen.count <= Self.maxTypes {
			let next = level.flatMap { $0.symbol.extends + $0.symbol.implements }.filter { seen.insert($0.lowercased()).inserted }
			if seen.contains(wanted) { return true }
			level = lookup(next)
		}
		return seen.contains(wanted)
	}
}
