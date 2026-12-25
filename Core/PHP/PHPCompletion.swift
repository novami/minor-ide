/// One proposal for the word at a place of a PHP file.
nonisolated public struct PHPProposal: Equatable, Sendable {
	/// Values of the protocol's `CompletionItemKind`.
	public enum Kind: Int, Sendable {
		case method = 2, function = 3, variable = 6, classType = 7, interface = 8, property = 10, enumType = 13
		case keyword = 14, enumCase = 20, constant = 21, trait = 22
	}

	public var label: String
	public var kind: Kind
	/// The namespace or the declaring class.
	public var detail: String?
	/// What typing is matched against.
	public var filterText: String
	/// Replaces the word, a snippet when `isSnippet`.
	public var insertText: String
	public var isSnippet = false
	/// A `use` line the name needs, and the byte offset it goes to.
	public var importText: String?
	public var importOffset: Int?
	/// What a function or method of PHP does.
	public var documentation: String?
}

nonisolated public struct PHPProposals: Sendable {
	public var items: [PHPProposal] = []
	/// Database tables whose columns are properties here.
	var tables: [String] = []
	/// Names were left out. Asking again with a longer word finds them.
	public var isIncomplete = false

	/// As the answer of a completion request, positions in UTF-16 units of `rope`.
	public func list(in rope: Rope) -> CompletionList {
		let items = items.enumerated().map { number, item -> JSONValue in
			var json: [String: JSONValue] = [
				"label": .string(item.label), "kind": .number(Double(item.kind.rawValue)),
				"filterText": .string(item.filterText), "insertText": .string(item.insertText),
				// The order here breaks ties of the matcher.
				"sortText": .string(String(100_000 + number)),
				"insertTextFormat": .number(item.isSnippet ? 2 : 1),
			]
			if let detail = item.detail { json["detail"] = .string(detail) }
			if let documentation = item.documentation { json["documentation"] = .string(documentation) }
			if let text = item.importText, let offset = item.importOffset {
				let position = rope.position(ofByte: offset, encoding: .utf16).json
				json["additionalTextEdits"] = [["range": ["start": position, "end": position], "newText": .string(text)]]
			}
			return .object(json)
		}
		var list = CompletionList(["isIncomplete": .bool(isIncomplete), "items": .array(items)])
		list.silentWords = PHPCompletion.keywords
		return list
	}
}

/// Proposals for members of statically known classes, variables, and names of classes,
/// functions and constants.
nonisolated public enum PHPCompletion {
	/// A word typed in full here is code of its own: Return must not turn it into a name.
	static let keywords: Set<String> = Set("""
	abstract and array as bool break callable case catch class clone const continue declare default do echo else
	elseif empty enddeclare endfor endforeach endif endswitch endwhile enum eval exit extends false final finally
	float fn for foreach function global goto if implements include include_once instanceof insteadof int interface
	isset iterable list match mixed namespace never new null object or parent print private protected public readonly
	require require_once return self static string switch throw trait true try unset use var void while xor yield
	""".split(whereSeparator: \.isWhitespace).map(String.init))

	/// Stands for the word being completed, so the file parses around it.
	private static let placeholder = Array("zzCompletedWord".utf8)

	static func proposals(at offset: Int, source: [UInt8], path: String, index: PHPIndex, database: PHPDatabase? = nil,
	                      given: [String: PHPType] = [:], unsaved: @escaping (String) -> [UInt8]? = { _ in nil }) -> PHPProposals {
		guard offset >= 0, offset <= source.count else { return PHPProposals() }
		var start = offset, end = offset
		while start > 0, isWord(source[start - 1]) { start -= 1 }
		while end < source.count, isWord(source[end]) { end += 1 }
		let prefix = String(decoding: source[start..<offset], as: UTF8.self)
		let before = start > 0 ? source[start - 1] : 0
		// Qualified names are not completed yet.
		if before == UInt8(ascii: "\\") { return PHPProposals() }
		var patched = source
		patched.replaceSubrange(start..<end, with: placeholder)
		var finder = PHPDefinition(index: index, path: path, unsaved: unsaved, tree: PHPParser.parse(patched))
		finder.followsTraitUsers = true
		finder.database = database
		finder.given = given
		finder.parsed[path] = PHPSymbolCollector.symbols(in: finder.tree)
		let isVariable = before == UInt8(ascii: "$")
		let word = Int32(isVariable ? start - 1 : start)
		guard let token = finder.tree.tokens.firstIndex(where: { $0.start == word }),
		      [.ident, .name, .variable].contains(finder.tree.tokens[token].kind) else { return PHPProposals() }
		finder.locate(token)
		finder.readScope(before: token)
		let called = source[end...].first { $0 != 0x20 && $0 != 0x09 } == UInt8(ascii: "(")
		var previous = token - 1
		while previous >= 0, finder.tree.tokens[previous].isTrivia { previous -= 1 }
		let op = previous >= 0 ? finder.tree.tokens[previous].op : 0
		if [PHPOp.arrow, PHPOp.nullsafe, PHPOp.doubleColon].contains(op) {
			return finder.members(isStatic: op == PHPOp.doubleColon, isVariable: isVariable, called: called)
		}
		if isVariable { return finder.variables(excluding: token) }
		// Nothing to offer right after an operator like `>` or `:` that is no member access.
		if prefix.isEmpty, before == UInt8(ascii: ">") || before == UInt8(ascii: ":") { return PHPProposals() }
		return finder.names(matching: prefix, token: token, called: called)
	}

	/// Classes and functions written with their namespace, for code that takes no `use`.
	/// `typed` is what precedes the caret, the namespace included.
	static func qualifiedNames(_ typed: String, in spaces: Set<PHPIndex.Space>, index: PHPIndex, called: Bool) -> PHPProposals {
		let rooted = typed.drop { $0 == "\\" }
		let split = rooted.lastIndex(of: "\\")
		let namespace = split.map { rooted[...$0].lowercased() } ?? ""
		let word = Array((split.map { String(rooted[rooted.index(after: $0)...]) } ?? String(rooted)).lowercased().utf8)
		guard !word.isEmpty || !namespace.isEmpty else { return PHPProposals() }
		let found = index.declarations(in: spaces, excluding: "") { PHPDefinition.matches(word, bytes: $0) }
			.filter { namespace.isEmpty || $0.symbol.name.lowercased().hasPrefix(namespace) }
		let ranked = found.map { declaration -> (rank: (Int, Int, String), symbol: PHPSymbol) in
			let name = declaration.symbol.name
			let short = PHPDefinition.short(name).lowercased()
			return ((short.utf8.starts(with: word) ? 0 : 1, short.utf8.count, name), declaration.symbol)
		}.sorted { $0.rank < $1.rank }
		var result = PHPProposals()
		var seen: Set<String> = []
		for (_, symbol) in ranked where seen.insert("\(PHPIndex.space(of: symbol)) " + symbol.name.lowercased()).inserted {
			if result.items.count == 200 {
				result.isIncomplete = true
				break
			}
			let short = PHPDefinition.short(symbol.name)
			let kind: PHPProposal.Kind = switch symbol.kind {
			case .interfaceType: .interface
			case .traitType: .trait
			case .enumType: .enumType
			case .function: .function
			default: .classType
			}
			let space = symbol.name.dropLast(short.count + 1)
			// Only what follows the namespace already written goes in.
			var item = PHPProposal(label: short, kind: kind, detail: space.isEmpty ? nil : String(space),
			                       filterText: short, insertText: String(symbol.name.dropFirst(namespace.count)))
			if symbol.kind == .function, !called {
				item.insertText = item.insertText.replacingOccurrences(of: "\\", with: "\\\\") + "($0)"
				item.isSnippet = true
			}
			result.items.append(item)
		}
		return result
	}

	static func isWord(_ byte: UInt8) -> Bool {
		(0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
			|| byte == 0x5F || byte >= 0x80
	}
}

// MARK: Members and variables

nonisolated private extension PHPDefinition {
	mutating func members(isStatic: Bool, isVariable: Bool, called: Bool) -> PHPProposals {
		guard chain.count > 1, let receiver = receiver(of: chain[chain.count - 2]) else { return PHPProposals() }
		let enclosing = enclosingType()?.name.lowercased()
		let isOwn = receiver.isParent || receiver.types.contains { $0.symbol.name.lowercased() == enclosing }
		var result = PHPProposals()
		if !isStatic { result.tables = receiver.written.tables }
		var seen: Set<String> = []
		var visited = Set(receiver.types.map { $0.symbol.name.lowercased() })
		// Private members are visible in the class itself and the traits it uses.
		var level = receiver.types.map { (symbol: $0.symbol, privates: isOwn && !receiver.isParent, isBuiltIn: PHPIndex.isBuiltIn($0.path)) }
		while !level.isEmpty, visited.count <= Self.maxTypes {
			var next: [(name: String, privates: Bool)] = []
			for type in level {
				for member in type.symbol.members {
					if member.modifiers.contains(.private) && !type.privates { continue }
					if member.modifiers.contains(.protected) && !isOwn { continue }
					guard var item = proposal(member, of: type.symbol.name, isStatic: isStatic, isRelative: receiver.isRelative,
					                          isParent: receiver.isParent, isVariable: isVariable, called: called),
					      seen.insert(member.kind == .method ? item.label.lowercased() : item.label).inserted else { continue }
					if type.isBuiltIn { item.documentation = PHPManual.description(of: member, in: type.symbol) }
					result.items.append(item)
				}
				next += type.symbol.traits.map { ($0, type.privates) }
				next += (type.symbol.extends + type.symbol.implements).map { ($0, false) }
			}
			level = next.filter { visited.insert($0.name.lowercased()).inserted }.flatMap { entry in
				lookup([entry.name]).map { (symbol: $0.symbol, privates: entry.privates, isBuiltIn: PHPIndex.isBuiltIn($0.path)) }
			}
		}
		result.items.sort { $0.filterText.lowercased() < $1.filterText.lowercased() }
		if !isStatic { result.items = rowProposals(of: receiver.written) + result.items }
		if isStatic, !isVariable, !receiver.types.isEmpty {
			result.items.append(PHPProposal(label: "class", kind: .keyword, filterText: "class", insertText: "class"))
		}
		return result
	}

	/// The columns a statement names and the rows foreign keys lead to. Those of whole tables are asked for later.
	func rowProposals(of type: PHPType) -> [PHPProposal] {
		var result: [PHPProposal] = []
		func add(_ name: String, _ detail: String?) {
			guard !name.isEmpty, name.utf8.allSatisfy(PHPCompletion.isWord), !result.contains(where: { $0.label == name }) else { return }
			result.append(PHPProposal(label: name, kind: .property, detail: detail, filterText: name, insertText: name))
		}
		for (source, isActive) in type.rowSources {
			for column in source.columns {
				let known = rowMembers(column.name, of: type).first
				add(column.name, known.map { $0.table + ($0.column.type.isEmpty ? "" : " · " + $0.column.type) } ?? column.table)
			}
			guard isActive, let database else { continue }
			for table in source.tables {
				for reference in database.references(from: table) { add(reference.name, "→ " + reference.table) }
			}
		}
		return result
	}

	/// The proposal for a member, nil when this access cannot reach it.
	func proposal(_ member: PHPSymbol, of owner: String, isStatic: Bool, isRelative: Bool, isParent: Bool,
	              isVariable: Bool, called: Bool) -> PHPProposal? {
		let declaredStatic = member.modifiers.contains(.static)
		let name = member.name
		var item = PHPProposal(label: name, kind: .property, detail: owner.isEmpty ? nil : owner,
		                       filterText: name, insertText: name)
		switch member.kind {
		case .method:
			// `self::` and `parent::` also call instance methods. Magic ones only the parent's.
			guard !isVariable, isStatic ? declaredStatic || isRelative : !declaredStatic,
			      isParent || !name.hasPrefix("__") else { return nil }
			item.kind = .method
			if !called {
				item.insertText = name + "($0)"
				item.isSnippet = true
			}
		case .property:
			guard isStatic == declaredStatic else { return nil }
			if isStatic {
				item.label = "$" + name
				// The `$` is already typed in a variable.
				if !isVariable { item.insertText = "$" + name }
			}
		case .classConstant, .enumCase:
			guard isStatic, !isVariable else { return nil }
			item.kind = member.kind == .enumCase ? .enumCase : .constant
		default:
			return nil
		}
		return item
	}

	/// Variables written in the surrounding function, or outside all functions.
	func variables(excluding token: Int) -> PHPProposals {
		// A parameter or property being declared is a new name.
		if chain.count > 1, [.parameter, .propertyElement].contains(tree.nodes[chain[chain.count - 2]].kind) {
			return PHPProposals()
		}
		let isolating: Set<PHPNodeKind> = [.function, .method, .closure]
		let owner = chain.last { isolating.contains(tree.nodes[$0].kind) } ?? 0
		let nested = isolating.union([.classBody])
		var skipped: [Range<Int>] = []
		var stack = tree.children(of: owner)
		while let node = stack.popLast() {
			if nested.contains(tree.nodes[node].kind) {
				skipped.append(Int(tree.nodes[node].firstToken)..<Int(tree.nodes[node].endToken))
			} else {
				stack += tree.children(of: node)
			}
		}
		skipped.sort { $0.lowerBound < $1.lowerBound }
		var names: Set<String> = []
		if chain.contains(where: { tree.nodes[$0].kind == .method }) { names.insert("this") }
		var next = 0
		var i = Int(tree.nodes[owner].firstToken)
		while i < min(Int(tree.nodes[owner].endToken), tree.tokens.count) {
			if next < skipped.count, i >= skipped[next].lowerBound {
				i = max(i, skipped[next].upperBound)
				next += 1
				continue
			}
			if i != token, tree.tokens[i].kind == .variable {
				let name = String(tree.text(of: tree.tokens[i]).dropFirst())
				if !name.isEmpty { names.insert(name) }
			}
			i += 1
		}
		return PHPProposals(items: names.sorted().map {
			PHPProposal(label: "$" + $0, kind: .variable, filterText: $0, insertText: $0)
		})
	}
}

// MARK: Names

nonisolated private extension PHPDefinition {
	static var maxNames: Int { 200 }

	mutating func names(matching prefix: String, token: Int, called: Bool) -> PHPProposals {
		guard chain.count > 1 else { return PHPProposals() }
		let node = chain[chain.count - 1], parent = chain[chain.count - 2]
		let word = previousWord(token)
		var spaces: Set<PHPIndex.Space> = [.type, .function, .constant]
		var useSpace: PHPIndex.Space?
		let owner = chain.last { tree.nodes[$0].kind == .useDeclaration }
		if let owner {
			useSpace = PHPNameScope.importSpace(owner, of: tree, skipping: 1) ?? .type
			spaces = [useSpace ?? .type]
		} else {
			switch tree.nodes[parent].kind {
			case .newExpression, .extendsClause, .implementsClause, .traitUse, .attribute:
				spaces = [.type]
			case .classDeclaration, .interfaceDeclaration, .traitDeclaration, .enumDeclaration, .function, .method,
			     .constElement, .enumCase:
				// A declared name is new, a constant's value is not.
				if tree.child(parent, .name) == node { return PHPProposals() }
			case .namespace, .goto, .label:
				return PHPProposals()
			default: break
			}
			if tree.nodes[node].kind == .namedType || word == "instanceof" || word == "new" { spaces = [.type] }
		}
		let typed = Array(prefix.lowercased().utf8)
		var found = index.declarations(in: spaces, excluding: path) { Self.matches(typed, bytes: $0) }
		found += (parsed[path] ?? []).filter { spaces.contains(PHPIndex.space(of: $0)) && Self.matches(typed, Self.short($0.name)) }
			.map { PHPIndex.Declaration(path: path, symbol: $0) }
		// Names beginning with the word first, shorter ones before longer ones.
		let ranked = found.map { declaration -> (rank: (Int, Int, Int, String), declaration: PHPIndex.Declaration) in
			let name = declaration.symbol.name
			let short = Self.short(name).lowercased()
			let local = name.lowercased() == scope.qualified(Self.short(name)).lowercased()
			return ((short.utf8.starts(with: typed) ? 0 : 1, local ? 0 : 1, short.utf8.count, name), declaration)
		}.sorted { $0.rank < $1.rank }
		var result = PHPProposals()
		var seen: Set<String> = []
		let place = importPlace(before: token)
		for (_, declaration) in ranked {
			let symbol = declaration.symbol
			let space = PHPIndex.space(of: symbol)
			let key = "\(space) " + (space == .constant ? symbol.name : symbol.name.lowercased())
			guard seen.insert(key).inserted else { continue }
			if result.items.count == Self.maxNames {
				result.isIncomplete = true
				break
			}
			var item = proposal(symbol, in: space, isImport: useSpace != nil, place: place, called: called)
			if PHPIndex.isBuiltIn(declaration.path) { item.documentation = PHPManual.description(of: symbol) }
			result.items.append(item)
		}
		return result
	}

	func proposal(_ symbol: PHPSymbol, in space: PHPIndex.Space, isImport: Bool,
	              place: (offset: Int, before: String, after: String)?, called: Bool) -> PHPProposal {
		let full = symbol.name
		let short = Self.short(full)
		let namespace = full.dropLast(short.count + 1)
		let kind: PHPProposal.Kind = switch symbol.kind {
		case .interfaceType: .interface
		case .traitType: .trait
		case .enumType: .enumType
		case .function: .function
		case .constant: .constant
		default: .classType
		}
		var item = PHPProposal(label: short, kind: kind, detail: namespace.isEmpty ? nil : String(namespace),
		                       filterText: short, insertText: short)
		if isImport {
			item.insertText = full
		} else {
			let meant = space == .type ? [scope.resolveClass(short)] : scope.candidates(short, in: space)
			let reaches = meant.contains { PHPIndex.declares(symbol, $0, in: space) }
			if !reaches {
				// The short name may already stand for something else here.
				let first = meant.first ?? short
				let taken = first.lowercased() != scope.qualified(short).lowercased() && first.lowercased() != short.lowercased()
					|| (parsed[path] ?? []).contains { PHPIndex.declares($0, scope.qualified(short), in: space) }
					|| !index.declarations(of: scope.qualified(short), in: space).isEmpty
				if let place, !taken {
					let keyword = space == .function ? "function " : space == .constant ? "const " : ""
					item.importOffset = place.offset
					item.importText = place.before + "use " + keyword + full + ";" + place.after
				} else {
					item.insertText = "\\" + full
				}
			}
		}
		if space == .function, !isImport, !called {
			item.insertText = item.insertText.replacingOccurrences(of: "\\", with: "\\\\") + "($0)"
			item.isSnippet = true
		}
		return item
	}

	/// Where a new `use` line goes: after the last one, else after the namespace, `declare` or
	/// the opening tag. nil when the file has none of these before the word.
	func importPlace(before token: Int) -> (offset: Int, before: String, after: String)? {
		var anchor: (offset: Int, before: String, after: String)?
		// `<?=` takes an expression only.
		if let open = tree.tokens.prefix(token).first(where: { $0.kind == .openTag }),
		   tree.text(of: open).lowercased().hasPrefix("<?php") {
			let ended = tree.text(of: open).last?.isNewline == true
			anchor = (Int(open.end), ended ? "\n" : "\n\n", ended ? "\n" : "")
		}
		var stack = [0]
		while let node = stack.popLast() {
			let first = Int(tree.nodes[node].firstToken), last = Int(tree.nodes[node].endToken) - 1
			guard first < token, first <= last, last < tree.tokens.count else { continue }
			switch tree.nodes[node].kind {
			case .useDeclaration:
				if last < token { anchor = (Int(tree.tokens[last].end), "\n", "") }
			case .namespace, .declare:
				if let end = (first..<token).first(where: { [";", "{"].contains(tree.text(of: tree.tokens[$0])) }) {
					anchor = (Int(tree.tokens[end].end), "\n\n", "")
				}
				stack += tree.children(of: node).reversed()
			case .file, .block:
				stack += tree.children(of: node).reversed()
			default: break
			}
		}
		return anchor
	}
}

nonisolated extension PHPDefinition {
	/// Whether the letters of `typed` (lowercase) appear in `name` in order.
	static func matches(_ typed: [UInt8], _ name: String) -> Bool {
		matches(typed, bytes: name.utf8)
	}

	static func matches(_ typed: [UInt8], bytes name: some Sequence<UInt8>) -> Bool {
		var next = 0
		for byte in name where next < typed.count {
			let lower = (0x41...0x5A).contains(byte) ? byte | 0x20 : byte
			if lower == typed[next] { next += 1 }
		}
		return next == typed.count
	}
}
