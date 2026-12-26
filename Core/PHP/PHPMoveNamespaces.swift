import Foundation

/// Namespaces that follow a file or folder moved in the project, where Composer finds classes by their folders (PSR-4), with every
/// place that names the types. As with `PHPMoveClass`, names that came from the namespace get a `use`, and texts are only offered.
nonisolated struct PHPMoveNamespaces: Sendable {
	struct Plan: Sendable {
		var edits: [String: [PHPMoveClass.Edit]] = [:]
		var possible: [PossibleChange] = []
		/// What the edits replace, lowercase.
		var replaced: Set<String> = []
		/// Files that get another namespace.
		var changed: Set<String> = []
		/// The new names of types by the old ones in lowercase.
		var types: [String: String] = [:]
	}

	/// A file whose place spells the name of a type in it.
	private struct Moved: Sendable {
		let namespace: String
		let names: [String]
		let rule: PHPAutoload.Rule
	}

	/// A name of one of the types as written, `old` in lowercase.
	private struct Place: Sendable {
		enum Kind: Sendable { case full, qualified, short }
		let range: Range<Int32>
		let written: String
		let old: String
		let kind: Kind
	}

	/// `use Old\{Foo, Bar as B};`
	private struct Group: Sendable {
		struct Member: Sendable {
			let text: String
			let old: String
			let alias: String?
		}

		let range: Range<Int32>
		let written: String
		let prefix: String
		let members: [Member]
	}

	private struct File: Sendable {
		var facts = PHPMoveClass.Facts()
		var places: [Place] = []
		var groups: [Group] = []
		/// What the names of types mean here, in lowercase.
		var meaning: [String: String] = [:]
		/// Names in strings and comments, of a type or a namespace.
		var mentions: [(range: Range<Int32>, name: String, isEscaped: Bool)] = []
	}

	let path: String
	private var moved: [String: Moved] = [:]
	private var files: [String: File] = [:]
	private var uncertain: [PossiblePlace] = []
	private let rules: [PHPAutoload.Rule]
	private let index: PHPIndex

	/// The files whose types may get another name.
	var ownFiles: Set<String> { Set(moved.keys) }
	var paths: Set<String> { Set(files.keys).union(uncertain.map(\.path)) }

	// MARK: Reading

	init(_ path: String, code: [String], rules: [PHPAutoload.Rule], index: PHPIndex, read: @escaping (String) -> [UInt8]?) {
		(self.path, self.rules, self.index) = (path, rules, index)
		var targets: Set<PHPUsages.Target> = [], shorts: Set<String> = [], names: Set<String> = [], spaces: Set<String> = []
		for file in code where PathMove.isInside(file, path) && file.hasSuffix(".php") {
			let types = index.symbols(in: file).filter { [.classType, .interfaceType, .traitType, .enumType].contains($0.kind) }
			guard let found = types.lazy.compactMap({ type in rules.first { Self.path(of: type.name, by: $0) == file }.map { (type, $0) } }).first,
			      let cut = found.0.name.lastIndex(of: "\\") else { continue }
			moved[file] = Moved(namespace: String(found.0.name[..<cut]), names: types.map(\.name), rule: found.1)
		}
		// A file with functions or several namespaces stays as it is.
		for file in moved.keys.sorted() {
			guard let source = read(file) else { moved[file] = nil; continue }
			var facts = PHPMoveClass.Facts()
			PHPMoveClass.layout(of: PHPParser.parse(source), into: &facts)
			let others = index.symbols(in: file).contains { [.function, .constant].contains($0.kind) }
			if others || !facts.supported || facts.namespaceName == nil || facts.anchor == nil { moved[file] = nil }
		}
		guard !moved.isEmpty else { return }
		for (file, item) in moved {
			for symbol in index.symbols(in: file) where item.names.contains(symbol.name) {
				targets.insert(.init(path: file, start: symbol.nameRange.lowerBound))
				shorts.insert(PHPDefinition.short(symbol.name).lowercased())
				names.insert(symbol.name.lowercased())
			}
			spaces.insert(item.namespace.lowercased())
		}
		if let own = Self.namespace(of: path, by: rules) { spaces.insert(own.lowercased()) }
		let words = shorts.union(spaces.map { PHPDefinition.short($0) })
		for file in code.sorted() {
			guard let source = read(file), moved[file] != nil || PHPUsages.contains(source, anyOf: words) else { continue }
			let view = PHPReading(file, source, index: index)
			var finder = PHPDefinition(index: index, path: file, unsaved: { _ in nil }, tree: PHPParser.parse(view.source))
			finder.bound = view.latte?.bound ?? [:]
			let matches = finder.matches(of: targets, named: shorts)
			uncertain += view.original(matches.mixed.map(\.range)).map { PossiblePlace(path: file, range: $0, reason: .elsewhere) }
			var result = File()
			if view.isPHP {
				result = Self.analyze(&finder, matches, names)
				if let item = moved[file] { PHPMoveClass.analyzeMoved(&finder, &result.facts, oldNamespace: item.namespace, old: "", index: index) }
			} else {
				for range in view.original(matches.sure.map(\.range)) {
					let place = Self.written(range, in: source), old = PHPNameScope.plain(place.text).lowercased()
					if names.contains(old) {
						result.places.append(Place(range: place.range, written: place.text, old: old, kind: .full))
					} else {
						uncertain.append(PossiblePlace(path: file, range: range, reason: .elsewhere))
					}
				}
			}
			result.mentions = Self.mentions(of: names.union(spaces.filter { $0.contains("\\") }), in: source)
			if view.isPHP {
				let statements = finder.tree.nodes.indices.filter { [.namespace, .useDeclaration].contains(finder.tree.nodes[$0].kind) }.compactMap { PHPMoveClass.nodeRange($0, in: finder.tree) }
				result.mentions.removeAll { mention in statements.contains { $0.overlaps(mention.range) } }
			}
			if moved[file] != nil || !result.places.isEmpty || !result.groups.isEmpty || !result.mentions.isEmpty { files[file] = result }
		}
	}

	private static func path(of name: String, by rule: PHPAutoload.Rule) -> String? {
		guard rule.prefix.isEmpty || name.hasPrefix(rule.prefix + "\\") else { return nil }
		let rest = name.dropFirst(rule.prefix.isEmpty ? 0 : rule.prefix.count + 1).replacing("\\", with: "/")
		return (rule.folder.isEmpty ? "" : rule.folder + "/") + rest + ".php"
	}

	/// The namespace that the types in a folder have.
	private static func namespace(of folder: String, by rules: [PHPAutoload.Rule]) -> String? {
		let rule = rules.filter { $0.folder.isEmpty || PathMove.isInside(folder, $0.folder) }.max { $0.folder.count < $1.folder.count }
		guard let rule else { return nil }
		let rest = folder.dropFirst(rule.folder.isEmpty ? 0 : rule.folder.count).split(separator: "/").map(String.init)
		guard rest.allSatisfy({ PHPRename.isIdentifier($0) && !PHPRename.keywords.contains($0.lowercased()) }) else { return nil }
		return ((rule.prefix.isEmpty ? [] : [rule.prefix]) + rest).joined(separator: "\\")
	}

	private static func isNameByte(_ byte: UInt8) -> Bool { PHPCompletion.isWord(byte) || byte >= 0x80 }

	/// The whole name that ends where its last part does.
	private static func written(_ range: Range<Int32>, in source: [UInt8]) -> (range: Range<Int32>, text: String) {
		var start = Int(range.lowerBound)
		while start > 0, isNameByte(source[start - 1]) || source[start - 1] == UInt8(ascii: "\\") { start -= 1 }
		return (Int32(start)..<range.upperBound, String(decoding: source[start..<Int(range.upperBound)], as: UTF8.self))
	}

	/// Full names written with `\` or `\\`.
	private static func mentions(of names: Set<String>, in source: [UInt8]) -> [(range: Range<Int32>, name: String, isEscaped: Bool)] {
		var found: [(range: Range<Int32>, name: String, isEscaped: Bool)] = []
		for word in source.split(whereSeparator: { !isNameByte($0) && $0 != UInt8(ascii: "\\") }) where word.contains(UInt8(ascii: "\\")) {
			var (start, end) = (word.startIndex, word.endIndex)
			while start < end, source[start] == UInt8(ascii: "\\") { start += 1 }
			while end > start, source[end - 1] == UInt8(ascii: "\\") { end -= 1 }
			let text = String(decoding: source[start..<end], as: UTF8.self), name = text.replacing("\\\\", with: "\\").lowercased()
			if names.contains(name) { found.append((Int32(start)..<Int32(end), name, text.contains("\\\\"))) }
		}
		return found
	}

	private static func analyze(_ finder: inout PHPDefinition, _ matches: PHPDefinition.Matches, _ names: Set<String>) -> File {
		let tree = finder.tree
		var file = File(), statements: [Range<Int32>] = []
		file.facts.source = tree.source
		file.facts.lineEnding = tree.source.contains(UInt8(ascii: "\r")) ? "\r\n" : "\n"
		PHPMoveClass.layout(of: tree, into: &file.facts)
		let scopes = tree.nodes.indices.filter { [.namespace, .useDeclaration].contains(tree.nodes[$0].kind) }
		for declaration in scopes {
			if let range = PHPMoveClass.nodeRange(declaration, in: tree) { statements.append(range) }
			guard tree.nodes[declaration].kind == .useDeclaration else { continue }
			let space = PHPNameScope.importSpace(declaration, of: tree, skipping: 1)
			for clause in tree.children(of: declaration, .useClause) {
				let inner = tree.children(of: clause, .useClause), written = tree.children(of: clause, .name)
				guard let first = written.first else { continue }
				if inner.isEmpty {
					guard space == nil, let range = PHPMoveClass.nodeRange(first, in: tree) else { continue }
					let text = tree.text(of: first), target = PHPNameScope.plain(text)
					file.meaning[(written.count > 1 ? tree.text(of: written[1]) : PHPDefinition.short(target)).lowercased()] = target.lowercased()
					if names.contains(target.lowercased()) { file.places.append(Place(range: range, written: text, old: target.lowercased(), kind: .full)) }
				} else {
					let prefix = PHPNameScope.plain(tree.text(of: first))
					let members = inner.map { member in
						let parts = tree.children(of: member, .name).map(tree.text(of:)), isType = (PHPNameScope.importSpace(member, of: tree, skipping: 0) ?? space) == nil
						let target = prefix + "\\" + (parts.first ?? ""), alias = parts.count > 1 ? parts[1] : nil
						if isType { file.meaning[(alias ?? PHPDefinition.short(target)).lowercased()] = target.lowercased() }
						return Group.Member(text: tree.text(of: member), old: isType ? target.lowercased() : "", alias: alias)
					}
					if members.contains(where: { names.contains($0.old) }), let range = PHPMoveClass.nodeRange(declaration, in: tree) {
						file.groups.append(Group(range: range, written: tree.text(of: declaration), prefix: prefix, members: members))
					}
				}
			}
		}
		for symbol in finder.index.symbols(in: finder.path) where symbol.kind != .function && symbol.kind != .constant {
			file.meaning[PHPDefinition.short(symbol.name).lowercased()] = symbol.name.lowercased()
		}
		var scope = PHPNameScope(), applied = 0
		let code = matches.sure.map { ($0.range, false) }, comments = matches.documented.map { ($0.range, true) }
		for (range, isComment) in (code + comments).sorted(by: { $0.0.lowerBound < $1.0.lowerBound }) {
			guard !statements.contains(where: { $0.contains(range.lowerBound) }) else { continue }
			while applied < scopes.count, tree.tokens[Int(tree.nodes[scopes[applied]].firstToken)].start <= range.lowerBound {
				scope.apply(scopes[applied], of: tree)
				applied += 1
			}
			let place = written(range, in: tree.source), old = scope.resolveClass(place.text).lowercased()
			if !place.text.contains("\\") {
				if scope.hasImport(place.text, in: .type) || !names.contains(old) { continue }
				file.places.append(Place(range: place.range, written: place.text, old: old, kind: .short))
				if !isComment { file.facts.viaNamespace.append(place.range) }
			} else if names.contains(old) {
				file.places.append(Place(range: place.range, written: place.text, old: old, kind: .qualified))
				if !isComment { file.facts.qualified.append(place.range) }
			} else if isComment, names.contains(place.text.lowercased()) {
				file.places.append(Place(range: place.range, written: place.text, old: place.text.lowercased(), kind: .full))
			}
		}
		return file
	}

	// MARK: Change

	/// `target` is the new path relative to the project. A type `renamed` at the same time has another file name too, and its short names
	/// change by `PHPRename`.
	func plan(to target: String, renamed: (old: String, new: String)? = nil) -> Plan {
		var plan = Plan(), spaces: [String: String] = [:], types: [String: String] = [:]
		/// Where Composer looks for a file is what gives it a name, unless the folder of the rule itself moves.
		func namespace(_ file: String, _ item: Moved) -> String? {
			let new = PathMove.moved(file, from: path, to: target)
			guard !PathMove.isInside(item.rule.folder, path), renamed != nil || LatteNavigation.name(new) == LatteNavigation.name(file) else { return nil }
			return Self.namespace(of: LatteNavigation.folder(new), by: rules).flatMap { $0.isEmpty || $0 == item.namespace ? nil : $0 }
		}
		func short(_ name: String) -> String {
			let short = PHPDefinition.short(name)
			return renamed.flatMap { $0.old.lowercased() == short.lowercased() ? $0.new : nil } ?? short
		}
		for (file, item) in moved {
			guard let new = namespace(file, item) else { continue }
			let names = item.names.map { new + "\\" + short($0) }
			// Another type has the name already.
			guard names.allSatisfy({ name in index.declarations(of: name, in: .type).allSatisfy { moved[$0.path] != nil } }) else { continue }
			spaces[file] = new
			for (old, name) in zip(item.names, names) { types[old.lowercased()] = name }
		}
		guard !spaces.isEmpty else { return plan }
		plan.changed = Set(spaces.keys)
		plan.types = types
		// A namespace is only offered in a text when all of it goes to one place.
		var whole: [String: String] = [:]
		for (_, items) in Dictionary(grouping: moved, by: { $0.value.namespace.lowercased() }) {
			let targets = Set(items.map { spaces[$0.key] ?? "" })
			if targets.count == 1, let new = targets.first, !new.isEmpty, let old = items.first?.value.namespace,
			   index.allSymbols().allSatisfy({ file, symbols in moved[file] != nil || !symbols.contains { $0.name.lowercased().hasPrefix(old.lowercased() + "\\") && $0.name.dropFirst(old.count + 1).contains("\\") == false } }) {
				whole[old.lowercased()] = new
			}
		}
		if LatteNavigation.name(path).contains(".") == false, let old = Self.namespace(of: path, by: rules), let new = Self.namespace(of: target, by: rules), whole[old.lowercased()] == nil,
		   !moved.values.contains(where: { $0.namespace.lowercased() == old.lowercased() }) { whole[old.lowercased()] = new }

		for (path, file) in files {
			let list = edits(file, spaces[path], types, short)
			if !list.isEmpty { plan.edits[path] = list.sorted { $0.range.lowerBound < $1.range.lowerBound } }
			for edit in list where !edit.range.isEmpty && !file.facts.source.isEmpty {
				plan.replaced.insert(String(decoding: file.facts.source[Int(edit.range.lowerBound)..<Int(edit.range.upperBound)], as: UTF8.self).lowercased())
			}
			plan.replaced.formUnion(file.places.map { $0.written.lowercased() })
			for mention in file.mentions {
				guard let new = types[mention.name] ?? whole[mention.name], !list.contains(where: { $0.range.overlaps(mention.range) }) else { continue }
				plan.possible.append(PossibleChange(place: .init(path: path, range: mention.range, reason: .text), text: mention.isEscaped ? new.replacing("\\", with: "\\\\") : new))
			}
		}
		plan.possible += uncertain.map { PossibleChange(place: $0, text: nil) }
		plan.possible.sort { ($0.place.path, $0.place.range.lowerBound) < ($1.place.path, $1.place.range.lowerBound) }
		return plan
	}

	private func edits(_ file: File, _ namespace: String?, _ types: [String: String], _ short: (String) -> String) -> [PHPMoveClass.Edit] {
		let facts = file.facts, own = namespace ?? facts.namespace
		var list: [PHPMoveClass.Edit] = [], lines: [String] = []
		func add(_ line: String) { if !lines.contains(line) { lines.append(line) } }
		if let namespace, let range = facts.namespaceName { list.append(.init(range: range, text: namespace)) }
		for place in file.places {
			let new = types[place.old]
			switch place.kind {
			case .full:
				if let new { list.append(.init(range: place.range, text: (place.written.hasPrefix("\\") ? "\\" : "") + new)) }
			case .qualified:
				if let new { list.append(.init(range: place.range, text: "\\" + new)) }
			case .short:
				// What stays is named as before, unless this file goes away from it.
				guard let name = new ?? (namespace == nil ? nil : fullName(place.old)) else { continue }
				let written = short(place.written).lowercased()
				if name.lowercased() == (own.isEmpty ? "" : own + "\\").lowercased() + written { continue }
				if let meaning = file.meaning[written], meaning != place.old || facts.anchor == nil {
					list.append(.init(range: place.range, text: "\\" + name))
				} else if facts.anchor == nil || !facts.supported {
					list.append(.init(range: place.range, text: "\\" + name))
				} else {
					add("use " + name + ";")
				}
			}
		}
		for group in file.groups {
			let going = group.members.filter { types[$0.old] != nil }, staying = group.members.filter { types[$0.old] == nil }
			guard !going.isEmpty else { continue }
			var statements = going.map { member in "use " + (types[member.old] ?? "") + (member.alias.map { " as " + $0 } ?? "") + ";" }
			if !staying.isEmpty {
				let start = group.written.prefix { $0 != "{" }, isLong = group.written.contains("\n")
				let members = staying.map(\.text).joined(separator: isLong ? "," + facts.lineEnding + "\t" : ", ")
				statements.insert(start + "{" + (isLong ? facts.lineEnding + "\t" + members + "," + facts.lineEnding : members) + "};", at: 0)
			}
			list.append(.init(range: group.range, text: statements.joined(separator: facts.lineEnding)))
		}
		if namespace != nil {
			for item in facts.relative { list.append(.init(range: item.range, text: item.text)) }
			for need in facts.needs {
				add("use " + (need.space == .function ? "function " : need.space == .constant ? "const " : "") + need.name + ";")
			}
		}
		if !lines.isEmpty, let anchor = facts.anchor {
			// After a group that changes too, the insertion is part of its new text.
			let text = PHPMoveClass.block(lines, after: anchor, eol: facts.lineEnding)
			if let at = list.firstIndex(where: { !$0.range.isEmpty && $0.range.upperBound == anchor.offset }) {
				list[at] = .init(range: list[at].range, text: list[at].text + text)
			} else {
				list.append(.init(range: anchor.offset..<anchor.offset, text: text))
			}
		}
		return list
	}

	/// The name of a type as it is declared.
	private func fullName(_ old: String) -> String? {
		moved.values.lazy.flatMap(\.names).first { $0.lowercased() == old }
	}
}
