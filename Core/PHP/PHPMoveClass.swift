/// Moves a class, interface, trait or enum into another namespace, in two steps: `prepare`
/// finds every place once, `plan` computes the edits for a namespace. Names that meant the type
/// through `use` keep their short name, files in the old namespace get a `use`, and the moved
/// file keeps the meaning of its own names. Strings, comments and doc tags are not rewritten.
nonisolated public struct PHPMoveClass: Sendable {
	public enum Refusal: Error, Equatable {
		/// No type declared in the project here.
		case unknown
		/// Declared by PHP, a package or a file outside the project.
		case outsideProject
		/// The file declares more than the type, or uses braced or several namespaces.
		case notAlone
		case invalidNamespace
		case sameNamespace
		case taken
		/// Composer has no folder for the new namespace.
		case noFolder
		case folderOutsideProject
		case targetExists
	}

	public struct Edit: Equatable, Sendable {
		public let range: Range<Int32>
		public let text: String
	}

	public struct Plan: Equatable, Sendable {
		/// By file, in no order. Insertions have an empty range.
		public let edits: [String: [Edit]]
		/// Old path to new path, empty when the file stays.
		public let moves: [String: String]
		/// What the edits replace, lowercase (to check the files did not change).
		public let replaced: Set<String>
		/// Places that mention the old name in strings or comments and stay as they are.
		public let unchanged: Int
		/// Places that may mean the type, those in strings and comments with the new name.
		public let possible: [PossibleChange]
		/// The new fully qualified name.
		public let fullName: String
	}

	/// The fully qualified name now.
	public let fullName: String
	public let namespace: String
	public let name: String
	/// Places that may or may not mean the type.
	private let possible: [PossiblePlace]
	public var uncertain: Int { possible.count }

	/// The files that change.
	public var paths: Set<String> { Set(facts.keys).union(possible.map(\.path)).union(mentions.keys) }

	/// The file that declares the type.
	public let path: String
	private let facts: [String: Facts]
	private let files: Set<String>
	private let index: PHPIndex
	private let autoload: PHPAutoload
	private let mentions: [String: [Mention]]

	/// The full name anywhere in a file, in a string with `\\` maybe twice.
	private struct Mention: Sendable {
		let range: Range<Int32>
		let isEscaped: Bool
	}

	// MARK: Facts

	/// A name written in the file, from its first byte, and whether it began with `\`.
	private struct Written: Sendable {
		let range: Range<Int32>
		let slash: Bool
	}

	/// `use Old\{Foo, Bar}`: the clause leaves the group, a statement of its own takes its place.
	private struct GroupImport: Sendable {
		/// The whole declaration, replaced when the clause is alone in it.
		let declaration: Range<Int32>
		/// The clause with its comma, nil when it is the only one.
		let removal: Range<Int32>?
		let alias: String?
	}

	private struct Anchor: Sendable {
		/// After the last `use`, the namespace statement, the `declare` or the open tag.
		let offset: Int32
		let kind: Kind
		/// A line break follows the open tag already.
		var blankFollows = false
		enum Kind: Sendable { case use, namespace, declare, openTag }
	}

	private struct Need: Hashable, Sendable {
		let space: PHPIndex.Space
		let name: String
	}

	private struct Replacement: Sendable {
		let range: Range<Int32>
		let text: String
	}

	private struct Facts: Sendable {
		var source: [UInt8] = []
		var isPHP = true
		var namespace = ""
		/// Names the type is written with, to rewrite as the new full name.
		var names: [Written] = []
		var imports: [Written] = []
		var groups: [GroupImport] = []
		/// Written with a namespace or `\`: rewritten as `\New\Name`.
		var qualified: [Range<Int32>] = []
		/// Written alone and found through the namespace of the file.
		var viaNamespace: [Range<Int32>] = []
		var supported = true
		var anchor: Anchor?
		/// Where `namespace` goes in a file without one.
		var namespaceAnchor: Anchor?
		var namespaceStatement: Range<Int32>?
		var namespaceName: Range<Int32>?
		/// Lowercase aliases of imported types and names of declared types.
		var taken: Set<String> = []
		var lineEnding = "\n"
		// The moved file only.
		var needs: [Need] = []
		var relative: [Replacement] = []
	}

	// MARK: Prepare

	/// What can be moved at the byte `offset` of `source`. `files` are the project's own,
	/// the only ones that change. `read` gives a file's current text.
	public static func prepare(at offset: Int, source: [UInt8], path: String, index: PHPIndex, autoload: PHPAutoload,
	                           files: [String], read: @escaping (String) -> [UInt8]?) throws -> PHPMoveClass {
		let reading = PHPReading(path, source, index: index)
		guard reading.isPHP else { throw Refusal.unknown }
		var finder = PHPDefinition(index: index, path: path, unsaved: read, tree: PHPParser.parse(reading.source))
		finder.parsed[path] = PHPSymbolCollector.symbols(in: finder.tree)
		let found = finder.find(at: offset)
		let types: Set<PHPSymbol.Kind> = [.classType, .interfaceType, .traitType, .enumType]
		guard let declaration = found.first, found.count == 1, types.contains(declaration.symbol.kind),
		      !declaration.symbol.name.isEmpty else { throw Refusal.unknown }
		let own = Set(files)
		guard own.contains(declaration.path), PHPAutoload.isPHP(declaration.path) else { throw Refusal.outsideProject }

		let full = declaration.symbol.name
		let short = PHPDefinition.short(full)
		let oldNamespace = full.contains("\\") ? String(full.dropLast(short.count + 1)) : ""
		let target = PHPUsages.Target(path: declaration.path, start: declaration.symbol.nameRange.lowerBound)
		let lowered = full.lowercased()

		var parsed = finder.parsed
		var facts: [String: Facts] = [:]
		var possible: [PossiblePlace] = []
		var mentions: [String: [Mention]] = [:]
		for file in own.sorted() {
			let isDeclaring = file == declaration.path
			guard let text = file == path ? source : read(file),
			      isDeclaring || PHPUsages.contains(text, Array(short.utf8)) else {
				if isDeclaring { throw Refusal.outsideProject }
				continue
			}
			let written = Self.occurrences(of: full, in: text)
			if !written.isEmpty { mentions[file] = written }
			let view = PHPReading(file, text, index: index)
			var other = PHPDefinition(index: index, path: file, unsaved: read, tree: PHPParser.parse(view.source))
			other.parsed = parsed
			other.parsed[file] = PHPSymbolCollector.symbols(in: other.tree)
			other.bound = view.latte?.bound ?? [:]
			defer { parsed = other.parsed }
			let matches = other.matches(of: [target], named: [short.lowercased()])
			possible += view.original(matches.mixed.map(\.range)).map { PossiblePlace(path: file, range: $0, reason: .elsewhere) }
			if view.isPHP {
				var result = Self.analyze(&other, matches: matches.sure.map(\.range), old: lowered)
				result.source = text
				if isDeclaring {
					guard result.supported, other.parsed[file]?.count == 1 else { throw Refusal.notAlone }
					Self.analyzeMoved(&other, &result, oldNamespace: oldNamespace, old: lowered, index: index)
					possible += other.tree.tokens.filter { $0.kind == .ident && other.tree.text(of: $0) == "__NAMESPACE__" }
						.map { PossiblePlace(path: file, range: $0.start..<$0.end, reason: .runTime) }
				}
				if !result.names.isEmpty || !result.imports.isEmpty || !result.groups.isEmpty || !result.qualified.isEmpty
					|| !result.viaNamespace.isEmpty || isDeclaring {
					facts[file] = result
				}
			} else {
				var result = Facts()
				result.isPHP = false
				result.source = text
				for range in view.original(matches.sure.map(\.range)) {
					if let written = Self.written(range, in: text, equalTo: lowered) {
						result.names.append(written)
					} else {
						possible.append(PossiblePlace(path: file, range: range, reason: .elsewhere))
					}
				}
				if !result.names.isEmpty { facts[file] = result }
			}
		}
		return PHPMoveClass(fullName: full, namespace: oldNamespace, name: short, possible: possible, path: declaration.path,
		                    facts: facts, files: own, index: index, autoload: autoload, mentions: mentions)
	}

	/// The name ending at `range` as written in `text`, when it is the whole `lowered` name.
	private static func written(_ range: Range<Int32>, in text: [UInt8], equalTo lowered: String) -> Written? {
		var start = Int(range.lowerBound)
		let end = Int(range.upperBound)
		guard end <= text.count else { return nil }
		while start > 0, isNameByte(text[start - 1]) || text[start - 1] == UInt8(ascii: "\\") { start -= 1 }
		let name = String(decoding: text[start..<end], as: UTF8.self).lowercased()
		let slash = name.hasPrefix("\\")
		guard (slash ? String(name.dropFirst()) : name) == lowered else { return nil }
		return Written(range: Int32(start)..<Int32(end), slash: slash)
	}

	private static func isNameByte(_ byte: UInt8) -> Bool {
		(UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte | 0x20) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
			|| byte == UInt8(ascii: "_") || byte >= 0x80
	}

	/// Whole-name occurrences of `name`, written with `\` or `\\`, ignoring case.
	private static func occurrences(of name: String, in text: [UInt8]) -> [Mention] {
		guard name.contains("\\") else { return [] }
		var result: [Mention] = []
		for needle in [name, name.replacingOccurrences(of: "\\", with: "\\\\")] {
			let bytes = Array(needle.utf8)
			guard text.count >= bytes.count else { continue }
			func lower(_ byte: UInt8) -> UInt8 { (0x41...0x5A).contains(byte) ? byte + 32 : byte }
			let first = lower(bytes[0])
			var i = 0
			while i <= text.count - bytes.count {
				defer { i += 1 }
				guard lower(text[i]) == first, bytes.indices.allSatisfy({ lower(text[i + $0]) == lower(bytes[$0]) }) else { continue }
				let after = i + bytes.count
				if after < text.count, isNameByte(text[after]) || text[after] == UInt8(ascii: "\\") { continue }
				// A longer name ends in this one. A leading `\` is fine.
				if i > 0, isNameByte(text[i - 1]) { continue }
				if needle == name, i > 1, text[i - 1] == UInt8(ascii: "\\"), isNameByte(text[i - 2]) { continue }
				result.append(Mention(range: Int32(i)..<Int32(after), isEscaped: needle != name))
			}
		}
		return result
	}

	private static func nodeRange(_ node: Int, in tree: PHPSyntaxTree) -> Range<Int32>? {
		let value = tree.nodes[node]
		guard value.firstToken < value.endToken else { return nil }
		return tree.tokens[Int(value.firstToken)].start..<tree.tokens[Int(value.endToken) - 1].end
	}

	// MARK: Analysis of a PHP file

	/// Imports, names and the layout of a file. `matches` are the last names that mean the type.
	private static func analyze(_ finder: inout PHPDefinition, matches: [Range<Int32>], old: String) -> Facts {
		let tree = finder.tree
		var facts = Facts()
		facts.lineEnding = tree.source.contains(UInt8(ascii: "\r")) ? "\r\n" : "\n"
		layout(of: tree, into: &facts)

		// Imports.
		var importedAs: [String: String] = [:]
		for declaration in tree.nodes.indices where tree.nodes[declaration].kind == .useDeclaration {
			let declarationSpace = PHPNameScope.importSpace(declaration, of: tree, skipping: 1)
			for clause in tree.children(of: declaration, .useClause) {
				let inner = tree.children(of: clause, .useClause)
				let names = tree.children(of: clause, .name)
				if inner.isEmpty {
					guard declarationSpace == nil, let first = names.first else { continue }
					let target = PHPNameScope.plain(tree.text(of: first))
					let alias = names.count > 1 ? tree.text(of: names[1]) : PHPDefinition.short(target)
					importedAs[alias.lowercased()] = target.lowercased()
					if target.lowercased() == old, let range = nodeRange(first, in: tree) {
						facts.imports.append(Written(range: range, slash: tree.text(of: first).hasPrefix("\\")))
					}
				} else if let prefix = names.first {
					for (position, member) in inner.enumerated() {
						guard PHPNameScope.importSpace(member, of: tree, skipping: 0) ?? declarationSpace == nil,
						      let first = tree.child(member, .name) else { continue }
						let target = PHPNameScope.plain(tree.text(of: prefix)) + "\\" + PHPNameScope.plain(tree.text(of: first))
						let memberNames = tree.children(of: member, .name)
						let alias = memberNames.count > 1 ? tree.text(of: memberNames[1]) : PHPDefinition.short(target)
						importedAs[alias.lowercased()] = target.lowercased()
						guard target.lowercased() == old, let whole = nodeRange(declaration, in: tree) else { continue }
						facts.groups.append(GroupImport(
							declaration: whole,
							removal: inner.count > 1 ? groupRemoval(position, of: inner, in: tree) : nil,
							alias: memberNames.count > 1 ? tree.text(of: memberNames[1]) : nil))
					}
				}
			}
		}
		facts.taken = Set(importedAs.filter { $0.value != old }.keys)
		for symbol in finder.parsed[finder.path] ?? [] where symbol.kind != .function && symbol.kind != .constant {
			facts.taken.insert(PHPDefinition.short(symbol.name).lowercased())
		}

		// Names.
		var byEnd: [Int32: Int] = [:]
		for (i, token) in tree.tokens.enumerated() where PHPUsages.named.contains(token.kind) { byEnd[token.end] = i }
		for range in matches {
			guard let i = byEnd[range.upperBound] else { continue }
			finder.locate(i)
			if finder.chain.contains(where: { tree.nodes[$0].kind == .useClause || tree.nodes[$0].kind == .namespace }) { continue }
			// The declared name itself.
			if let node = finder.chain.last, finder.chain.count > 1, tree.nodes[node].kind == .name {
				let parent = finder.chain[finder.chain.count - 2]
				if [.classDeclaration, .interfaceDeclaration, .traitDeclaration, .enumDeclaration].contains(tree.nodes[parent].kind),
				   tree.child(parent, .name) == node { continue }
			}
			let token = tree.tokens[i]
			let text = tree.text(of: token)
			let whole = token.start..<token.end
			if text.contains("\\") {
				facts.qualified.append(whole)
			} else {
				finder.scope = PHPNameScope()
				finder.readScope(before: i)
				if !finder.scope.hasImport(text, in: .type) { facts.viaNamespace.append(whole) }
			}
		}
		return facts
	}

	/// The clause `position` of a group with its comma and the space after it.
	private static func groupRemoval(_ position: Int, of clauses: [Int], in tree: PHPSyntaxTree) -> Range<Int32>? {
		guard let range = nodeRange(clauses[position], in: tree) else { return nil }
		let source = tree.source
		var end = Int(range.upperBound)
		if position < clauses.count - 1 || source[end...].first(where: { !$0.isASCIISpace }) == UInt8(ascii: ",") {
			// The comma that follows, and the space up to the next clause.
			while end < source.count, source[end].isASCIISpace { end += 1 }
			if end < source.count, source[end] == UInt8(ascii: ",") { end += 1 }
			while end < source.count, source[end].isASCIISpace { end += 1 }
			return range.lowerBound..<Int32(end)
		}
		// The last one: the comma before it goes.
		var start = Int(range.lowerBound)
		while start > 0, source[start - 1].isASCIISpace { start -= 1 }
		if start > 0, source[start - 1] == UInt8(ascii: ",") { start -= 1 }
		return Int32(start)..<range.upperBound
	}

	/// Where imports and a `namespace` statement go.
	private static func layout(of tree: PHPSyntaxTree, into facts: inout Facts) {
		let namespaces = tree.nodes.indices.filter { tree.nodes[$0].kind == .namespace }
		facts.supported = namespaces.count <= 1 && !namespaces.contains { tree.text(of: $0).contains("{") }
		guard facts.supported else { return }
		let root = tree.children(of: 0)
		if let node = namespaces.first {
			facts.namespaceStatement = nodeRange(node, in: tree)
			if let name = tree.child(node, .name) {
				facts.namespaceName = nodeRange(name, in: tree)
				facts.namespace = PHPNameScope.plain(tree.text(of: name))
			}
		}
		func end(_ node: Int) -> Int32? { nodeRange(node, in: tree)?.upperBound }
		if let use = root.last(where: { tree.nodes[$0].kind == .useDeclaration }), let offset = end(use) {
			facts.anchor = Anchor(offset: offset, kind: .use)
		} else if let node = namespaces.first, let offset = end(node) {
			facts.anchor = Anchor(offset: offset, kind: .namespace)
		}
		if let declare = root.last(where: { tree.nodes[$0].kind == .declare }), let offset = end(declare) {
			facts.namespaceAnchor = Anchor(offset: offset, kind: .declare)
		} else if let tag = tree.tokens.first, tag.kind == .openTag, tree.source[Int(tag.end) - 1].isASCIISpace {
			let next = Int(tag.end)
			facts.namespaceAnchor = Anchor(offset: tag.end, kind: .openTag,
			                               blankFollows: next < tree.source.count && (tree.source[next] == 0x0A || tree.source[next] == 0x0D))
		}
		if facts.anchor == nil { facts.anchor = facts.namespaceAnchor }
	}

	/// Names of the moved file that only mean something through its old namespace.
	private static func analyzeMoved(_ finder: inout PHPDefinition, _ facts: inout Facts, oldNamespace: String,
	                                 old: String, index: PHPIndex) {
		let tree = finder.tree
		let scopes = tree.nodes.indices.filter { tree.nodes[$0].kind == .namespace || tree.nodes[$0].kind == .useDeclaration }
		var applied = 0
		var scope = PHPNameScope()
		let reserved = PHPRename.typeNames.union(["static", "array", "callable"])
		var seen: Set<Need> = []
		var skip = Set(facts.qualified.map(\.lowerBound))
		skip.formUnion(facts.viaNamespace.map(\.lowerBound))
		for (i, token) in tree.tokens.enumerated() where token.kind == .ident || token.kind == .name {
			while applied < scopes.count, tree.nodes[scopes[applied]].firstToken <= Int32(i) {
				scope.apply(scopes[applied], of: tree)
				applied += 1
			}
			guard !skip.contains(token.start) else { continue }
			finder.scope = scope
			guard let reference = finder.reference(at: i) else { continue }
			let text = reference.text, space = reference.space
			if text.hasPrefix("\\") { continue }
			if text.contains("\\") {
				let first = String(text.prefix { $0 != "\\" })
				if first.lowercased() != "namespace", scope.hasImport(first, in: .type) { continue }
				let resolved = scope.candidates(text, in: space).first ?? text
				if resolved.lowercased() == old { continue }
				facts.relative.append(Replacement(range: token.start..<token.end, text: "\\" + resolved))
				continue
			}
			switch space {
			case .type:
				guard !reserved.contains(text.lowercased()), !scope.hasImport(text, in: .type),
				      scope.resolveClass(text).lowercased() != old else { continue }
				let need = Need(space: .type, name: oldNamespace.isEmpty ? text : oldNamespace + "\\" + text)
				if seen.insert(need).inserted { facts.needs.append(need) }
			case .function, .constant:
				guard !oldNamespace.isEmpty, !scope.hasImport(text, in: space) else { continue }
				let name = oldNamespace + "\\" + text
				guard !index.declarations(of: name, in: space).isEmpty else { continue }
				let need = Need(space: space, name: name)
				if seen.insert(need).inserted { facts.needs.append(need) }
			}
		}
	}

	// MARK: Plan

	/// The edits for moving the type into `newNamespace` (empty for the global namespace).
	public func plan(to newNamespace: String) throws -> Plan {
		var target = newNamespace.trimmingCharacters(in: .whitespaces)
		if target.hasPrefix("\\") { target.removeFirst() }
		if target.hasSuffix("\\") { target.removeLast() }
		let segments = target.isEmpty ? [] : target.split(separator: "\\", omittingEmptySubsequences: false).map(String.init)
		guard segments.allSatisfy({ PHPRename.isIdentifier($0) && !PHPRename.keywords.contains($0.lowercased())
			&& !PHPRename.typeNames.contains($0.lowercased()) && $0.lowercased() != "static" }) else { throw Refusal.invalidNamespace }
		if target.lowercased() == namespace.lowercased() { throw Refusal.sameNamespace }
		let newName = target.isEmpty ? name : target + "\\" + name
		if !index.declarations(of: newName, in: .type).isEmpty { throw Refusal.taken }

		var moves: [String: String] = [:]
		if let destination = try destination(of: newName) {
			if files.contains(destination) { throw Refusal.targetExists }
			moves[path] = destination
		}

		var edits: [String: [Edit]] = [:]
		var replaced: Set<String> = []
		for (file, facts) in facts {
			var list = try edit(file == path, facts, new: newName, namespace: target)
			Self.merge(&list)
			guard !list.isEmpty else { continue }
			for item in list where !item.range.isEmpty {
				let text = String(decoding: facts.source[Int(item.range.lowerBound)..<Int(item.range.upperBound)], as: UTF8.self)
				replaced.insert(text.lowercased())
			}
			edits[file] = list.sorted { $0.range.lowerBound < $1.range.lowerBound }
		}
		var changes: [PossibleChange] = []
		for (file, places) in mentions.sorted(by: { $0.key < $1.key }) {
			for mention in places where edits[file]?.contains(where: { $0.range.overlaps(mention.range) }) != true {
				let text = mention.isEscaped ? newName.replacingOccurrences(of: "\\", with: "\\\\") : newName
				changes.append(PossibleChange(place: PossiblePlace(path: file, range: mention.range, reason: .text), text: text))
			}
		}
		let others = possible.filter { place in !changes.contains { $0.place.path == place.path && $0.place.range.overlaps(place.range) } }
		return Plan(edits: edits, moves: moves, replaced: replaced, unchanged: changes.count,
		            possible: changes + others.map { PossibleChange(place: $0, text: nil) }, fullName: newName)
	}

	/// Insertions at one place become one, in the order they were made.
	private static func merge(_ list: inout [Edit]) {
		var merged: [Edit] = []
		var places: [Int32: Int] = [:]
		for item in list {
			if item.range.isEmpty, let at = places[item.range.lowerBound] {
				merged[at] = Edit(range: item.range, text: merged[at].text + item.text)
			} else {
				if item.range.isEmpty { places[item.range.lowerBound] = merged.count }
				merged.append(item)
			}
		}
		list = merged
	}

	private func edit(_ isMoved: Bool, _ facts: Facts, new: String, namespace newNamespace: String) throws -> [Edit] {
		var list: [Edit] = []
		let full = "\\" + new
		let eol = facts.lineEnding
		for item in facts.names + facts.imports {
			list.append(Edit(range: item.range, text: (item.slash ? "\\" : "") + new))
		}
		for range in facts.qualified { list.append(Edit(range: range, text: full)) }
		for item in facts.relative { list.append(Edit(range: item.range, text: item.text)) }

		var lines: [String] = []
		func add(_ line: String) { if !lines.contains(line) { lines.append(line) } }

		// Groups give their member up. The new statement is a line after the group.
		for group in facts.groups {
			let statement = "use " + new + (group.alias.map { " as " + $0 } ?? "") + ";"
			if let removal = group.removal {
				list.append(Edit(range: removal, text: ""))
				list.append(Edit(range: group.declaration.upperBound..<group.declaration.upperBound, text: eol + statement))
			} else {
				list.append(Edit(range: group.declaration, text: statement))
			}
		}

		if !isMoved, !facts.viaNamespace.isEmpty, facts.namespace.lowercased() != newNamespace.lowercased() {
			let conflict = facts.taken.contains(name.lowercased())
			if conflict || facts.anchor == nil || !facts.supported {
				for range in facts.viaNamespace { list.append(Edit(range: range, text: full)) }
			} else {
				add("use " + new + ";")
			}
		}

		if isMoved {
			for need in facts.needs {
				let kind = need.space == .function ? "function " : need.space == .constant ? "const " : ""
				add("use " + kind + need.name + ";")
			}
			// Without a place for them the moved file would change its meaning.
			if facts.namespaceStatement == nil, !newNamespace.isEmpty, facts.namespaceAnchor == nil { throw Refusal.notAlone }
			if !lines.isEmpty, facts.anchor == nil { throw Refusal.notAlone }
			list += movedNamespace(facts, newNamespace: newNamespace, lines: &lines)
		}

		if !lines.isEmpty, let anchor = facts.anchor {
			list.append(Edit(range: anchor.offset..<anchor.offset, text: Self.block(lines, after: anchor, eol: eol)))
		}
		return list
	}

	/// The namespace statement of the moved file.
	private func movedNamespace(_ facts: Facts, newNamespace: String, lines: inout [String]) -> [Edit] {
		let eol = facts.lineEnding
		if let statement = facts.namespaceStatement {
			if !newNamespace.isEmpty {
				return facts.namespaceName.map { [Edit(range: $0, text: newNamespace)] } ?? []
			}
			// Without a namespace, the imports take the place of the statement.
			var end = Int(statement.upperBound)
			var breaks = 0
			while end < facts.source.count, facts.source[end].isASCIISpace, breaks < 2 {
				if facts.source[end] == UInt8(ascii: "\n") { breaks += 1 }
				end += 1
			}
			if !lines.isEmpty, facts.anchor?.kind == .namespace {
				defer { lines = [] }
				return [Edit(range: statement.lowerBound..<Int32(end), text: lines.joined(separator: eol) + eol + eol)]
			}
			return [Edit(range: statement.lowerBound..<Int32(end), text: "")]
		}
		guard !newNamespace.isEmpty, let anchor = facts.namespaceAnchor else { return [] }
		var pieces = ["namespace " + newNamespace + ";"]
		if !lines.isEmpty, facts.anchor?.offset == anchor.offset, facts.anchor?.kind == anchor.kind {
			pieces.append(lines.joined(separator: eol))
			lines = []
		}
		return [Edit(range: anchor.offset..<anchor.offset, text: Self.block(pieces, after: anchor, eol: eol, separated: true))]
	}

	/// Statements to insert after `kind`. `separated` leaves a blank line between them.
	private static func block(_ lines: [String], after anchor: Anchor, eol: String, separated: Bool = false) -> String {
		let body = lines.joined(separator: separated ? eol + eol : eol)
		switch anchor.kind {
		case .use: return eol + body
		case .namespace, .declare: return eol + eol + body
		case .openTag: return eol + body + eol + (anchor.blankFollows ? "" : eol)
		}
	}

	// MARK: Folder

	/// Where the file goes, nil when it stays.
	private func destination(of newName: String) throws -> String? {
		let rules = autoload.psr4
		func relative(_ name: String, under prefix: String) -> String? {
			if prefix.isEmpty { return name.replacingOccurrences(of: "\\", with: "/") }
			guard name.hasPrefix(prefix + "\\") else { return nil }
			return String(name.dropFirst(prefix.count + 1)).replacingOccurrences(of: "\\", with: "/")
		}
		func join(_ folder: String, _ rest: String) -> String { (folder.isEmpty ? "" : folder + "/") + rest + ".php" }
		// The file follows a PSR-4 rule: the new name needs one too.
		if rules.contains(where: { rule in relative(fullName, under: rule.prefix).map { join(rule.folder, $0) == path } == true }) {
			for rule in rules {
				if let rest = relative(newName, under: rule.prefix) { return join(rule.folder, rest) }
			}
			throw Refusal.noFolder
		}
		// Otherwise as much of the old path as spells the old name decides, and the file stays when
		// the new name does not begin the same way.
		let parts = path.dropLast(4).split(separator: "/").map(String.init)
		let oldParts = fullName.split(separator: "\\").map(String.init)
		var matched = 0
		while matched < min(parts.count, oldParts.count), parts[parts.count - 1 - matched] == oldParts[oldParts.count - 1 - matched] {
			matched += 1
		}
		guard matched > 0 else { return nil }
		let prefix = oldParts.dropLast(matched).joined(separator: "\\")
		let base = parts.dropLast(matched).joined(separator: "/")
		guard let rest = relative(newName, under: prefix) else { return nil }
		return join(base, rest)
	}
}

nonisolated extension PHPDefinition {
	/// The name a token writes where it names a class, a called function or a constant.
	/// `scope` must be the one in effect there.
	mutating func reference(at token: Int) -> (text: String, space: PHPIndex.Space)? {
		locate(token)
		guard let node = chain.last, chain.count > 1 else { return nil }
		let parent = chain[chain.count - 2]
		let text = tree.text(of: node)
		switch tree.nodes[node].kind {
		case .namedType: return (text, .type)
		case .name:
			let isFirst = tree.children(of: parent).first == node
			switch tree.nodes[parent].kind {
			case .newExpression, .extendsClause, .implementsClause, .traitUse, .attribute:
				return (text, .type)
			case .staticCall, .classConstFetch, .staticPropertyFetch:
				return isFirst ? (text, .type) : nil
			case .call:
				return (text, isFirst ? .function : .constant)
			case .methodCall, .propertyFetch:
				return isFirst ? (text, .constant) : nil
			case .classDeclaration, .interfaceDeclaration, .traitDeclaration, .enumDeclaration, .function, .method,
			     .constElement, .classConst, .enumCase, .useClause, .namespace, .goto, .label, .traitAdaptation, .propertyHook, .declare:
				return nil
			case .argument:
				return isFirst && tree.children(of: parent).count > 1 ? nil : (text, .constant)
			default:
				return (text, previousWord(token) == "instanceof" ? .type : .constant)
			}
		default: return nil
		}
	}
}
