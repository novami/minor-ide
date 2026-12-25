import Foundation

/// The filters that the project itself adds to its templates: by `addFilter()` in PHP and NEON, by an extension
/// of Latte and by `#[TemplateFilter]`.
nonisolated struct LatteFilters {
	struct Filter {
		let name: String
		/// Where the name is written.
		let place: PHPIndex.Declaration
		/// What the filter runs, empty for a closure and what is not known.
		var functions: [PHPIndex.Declaration] = []
		/// `Filters::money()`
		var origin: String?
		/// The name is that of a method with `#[TemplateFilter]`.
		var isMethod = false
	}

	private struct Found {
		var filters: [Filter] = []
		/// Whether every name is written out.
		var isComplete = true
		/// Templates may come from elsewhere than from files.
		var hasLoader = false

		func named(_ name: String) -> [Filter] { filters.filter { $0.name.lowercased() == name.lowercased() } }
	}

	private static let words = ["addFilter", "getFilters", "TemplateFilter", "setLoader"].map { Array($0.utf8) }
	/// Beside those that are offered: older names and those of packages of Nette.
	private static let more = """
	absoluteUrl breaklines datastream escape escapeCss escapeHtml escapeHtmlComment escapeICal escapeJs escapeXml firstLower limit map
	modifyDate noescape replaceRe striphtml stripTags toggle translate
	""".split(whereSeparator: \.isWhitespace).map(String.init)
	private static let core = "vendor/latte/latte/src/Latte/Essential/CoreExtension.php"
	private static let packages = "vendor/composer/installed.json"

	let owners: LatteOwners
	private var navigation: LatteNavigation { owners.navigation }

	// MARK: Questions

	/// What the filter named at the place runs, else where the project adds it.
	func definitions(at offset: Int, source: [UInt8]) -> [PHPIndex.Declaration] {
		guard let name = Self.name(at: offset, in: source) else { return [] }
		let own = read().named(name)
		if !own.isEmpty {
			return own.flatMap { $0.functions.isEmpty ? [$0.place] : $0.functions }.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
		}
		return navigation.index.declarations(of: "Latte\\Essential\\Filters", in: .type).flatMap { type in
			type.symbol.members.filter { $0.kind == .method && $0.name.lowercased() == name.lowercased() }.map { .init(path: type.path, symbol: $0) }
		}
	}

	/// Every filter that the project adds.
	func own() -> [Filter] { read().filters }

	/// The names of Latte and Nette in lowercase.
	static var builtIn: Set<String> { Set((LatteCode.filters + more).map { $0.lowercased() }) }

	func proposals() -> [PHPProposal] {
		var seen: Set<String> = []
		return read().filters.filter { seen.insert($0.name).inserted }.sorted { $0.name < $1.name }.map {
			PHPProposal(label: $0.name, kind: .function, detail: $0.origin, filterText: $0.name, insertText: $0.name)
		}
	}

	/// Filters that nothing adds, and files and blocks that do not exist.
	func problems(source: [UInt8], path: String, exists: (String) -> Bool) -> [PHPInspection] {
		let names = LatteCode(template: source, index: navigation.index).filterNames.map { (String(decoding: source[$0], as: UTF8.self), $0) }
		let known = Self.builtIn
		let unknown = names.filter { !known.contains($0.0.lowercased()) }
		let blocks = LatteBlocks(navigation: navigation).problems(source: source, path: path, exists: exists)
		guard !unknown.isEmpty || !blocks.isEmpty else { return [] }
		let found = read()
		var result = found.hasLoader ? [] : blocks
		let missing = unknown.filter { found.named($0.0).isEmpty }
		if found.isComplete, !missing.isEmpty, let installed = installed() {
			result += missing.filter { !installed.contains($0.0.lowercased()) }.map { PHPInspection(kind: .unknownFilter, name: $0.0, range: $0.1) }
		}
		return result
	}

	// MARK: Template

	/// The word after a `|` in a tag or an attribute.
	static func name(at offset: Int, in source: [UInt8]) -> String? {
		guard offset >= 0, offset <= source.count else { return nil }
		var start = offset, end = offset
		while start > 0, PHPCompletion.isWord(source[start - 1]) { start -= 1 }
		while end < source.count, PHPCompletion.isWord(source[end]) { end += 1 }
		var bar = start - 1
		while bar >= 0, source[bar].isASCIISpace { bar -= 1 }
		guard start < end, bar > 0, source[bar] == UInt8(ascii: "|"), source[bar - 1] != UInt8(ascii: "|") else { return nil }
		let template = LatteTemplate(source: source)
		guard template.tags.contains(where: { $0.name != "varType" && $0.arguments.contains(start) }) || template.attributes.contains(where: { $0.value.contains(start) }) else { return nil }
		return String(decoding: source[start..<end], as: UTF8.self)
	}

	// MARK: Code

	private func read() -> Found {
		var result = Found()
		for path in navigation.files.sorted() where path.hasSuffix(".php") || PHPReading.isNEON(path) {
			guard let source = navigation.read(path), Self.words.contains(where: { PHPUsages.contains(source, $0) }) else { continue }
			if PHPReading.isNEON(path) { read(neon: source, path, into: &result) } else { read(php: path, into: &result) }
		}
		return result
	}

	/// `addFilter(money, App\Filters::money)`
	private func read(neon source: [UInt8], _ path: String, into result: inout Found) {
		let tokens = NEONParser.tokens(of: source)
		func text(_ at: Int) -> (text: String, range: Range<Int>)? {
			guard tokens.indices.contains(at), [.literal, .string].contains(tokens[at].kind) else { return nil }
			let range = tokens[at].kind == .string ? tokens[at].range.dropFirst().dropLast() : tokens[at].range
			return (String(decoding: source[range], as: UTF8.self), range.lowerBound..<range.upperBound)
		}
		for at in tokens.indices {
			guard let called = text(at)?.text.split(separator: ":").last.map(String.init)?.drop(while: { $0 == "$" || $0 == "@" }) else { continue }
			if called == "setLoader" { result.hasLoader = true }
			if called == "addFilterLoader" { result.isComplete = false }
			guard called == "addFilter", at + 1 < tokens.count, tokens[at + 1].kind == .char(UInt8(ascii: "(")) else { continue }
			guard let name = text(at + 2), Self.isName(name.text) else {
				result.isComplete = false
				continue
			}
			var filter = Filter(name: name.text, place: Self.place(name.text, path, Int32(name.range.lowerBound)..<Int32(name.range.upperBound)))
			let parts = text(at + 4)?.text.components(separatedBy: "::") ?? []
			if parts.count == 2 {
				var finder = PHPDefinition(index: navigation.index, path: path, unsaved: { _ in nil }, tree: PHPParser.parse([]))
				set(finder.search(parts[1], [.method], in: finder.lookup([parts[0]])), to: &filter)
			}
			result.filters.append(filter)
		}
	}

	private func read(php path: String, into result: inout Found) {
		guard var finder = owners.finder(path) else { return }
		let tree = finder.tree
		func add(_ name: String, _ place: Range<Int32>, _ function: Int?) {
			var filter = Filter(name: name, place: Self.place(name, path, place))
			if let function { set(finder.functions(givenBy: function), to: &filter) }
			result.filters.append(filter)
		}
		for node in finder.nodes(below: 0) {
			switch tree.nodes[node].kind {
			case .methodCall:
				let values = finder.values(of: node)
				switch finder.memberName(of: node)?.text {
				case "setLoader": result.hasLoader = true
				case "addFilterLoader": result.isComplete = false
				// Fields of forms have filters without a name.
				case "addFilter" where values.count > 1:
					if let name = finder.key(values[0]), Self.isName(name) { add(name, finder.place(of: name, at: values[0]), values[1]) } else { result.isComplete = false }
				default: break
				}
			case .method:
				guard let name = tree.child(node, .name) else { continue }
				let written = tree.text(of: name)
				if tree.children(of: node, .attributeGroup).flatMap({ tree.children(of: $0, .attribute) })
					.contains(where: { tree.child($0, .name).map { PHPDefinition.short(tree.text(of: $0)) } == "TemplateFilter" }) {
					let start = tree.tokens[Int(tree.nodes[name].firstToken)].start
					var filter = Filter(name: written, place: Self.place(written, path, start..<start + Int32(written.utf8.count)), isMethod: true)
					set((finder.parsed[path] ?? []).flatMap(\.members).filter { $0.nameRange.lowerBound == start }.map { .init(path: path, symbol: $0) }, to: &filter)
					result.filters.append(filter)
				}
				// Other classes have filters of their own kind.
				guard written.lowercased() == "getfilters", isInExtension(node, finder) else { continue }
				for inner in finder.nodes(below: node) where tree.nodes[inner].kind == .returnStatement {
					guard let array = tree.children(of: inner).first, tree.nodes[array].kind == .arrayLiteral else {
						result.isComplete = false
						continue
					}
					for element in tree.children(of: array) {
						let parts = tree.children(of: element)
						if parts.count == 2, let name = finder.key(parts[0]) { add(name, finder.place(of: name, at: parts[0]), parts[1]) } else { result.isComplete = false }
					}
				}
			default: break
			}
		}
	}

	private func isInExtension(_ method: Int, _ finder: PHPDefinition) -> Bool {
		guard let name = finder.tree.child(method, .name) else { return false }
		let start = finder.tree.tokens[Int(finder.tree.nodes[name].firstToken)].start
		return (finder.parsed[finder.path] ?? []).contains { type in
			type.members.contains { $0.nameRange.lowerBound == start } && type.extends.contains { $0.hasSuffix("Extension") }
		}
	}

	private static func isName(_ text: String) -> Bool { !text.isEmpty && text.utf8.allSatisfy(PHPCompletion.isWord) }

	private static func place(_ name: String, _ path: String, _ range: Range<Int32>) -> PHPIndex.Declaration {
		.init(path: path, symbol: PHPSymbol(kind: .property, name: name, nameRange: range, range: range))
	}

	private func set(_ functions: [PHPIndex.Declaration], to filter: inout Filter) {
		filter.functions = functions
		filter.origin = functions.first.map { function in
			let type = navigation.index.symbols(in: function.path).first { $0.members.contains { $0.nameRange == function.symbol.nameRange } }
			return (type.map { PHPDefinition.short($0.name) + "::" } ?? "") + PHPDefinition.short(function.symbol.name) + "()"
		}
	}

	/// The filters of installed extensions in lowercase, nil when a package may add some in another way.
	private func installed() -> Set<String>? {
		guard navigation.read(Self.core) != nil, let list = navigation.read(Self.packages), let json = try? JSONSerialization.jsonObject(with: Data(list)) else { return nil }
		guard let packages = (json as? [String: Any])?["packages"] as? [[String: Any]] ?? json as? [[String: Any]] else { return nil }
		let nette = ["nette/", "latte/", "tracy/"]
		for package in packages {
			guard let name = package["name"] as? String, !nette.contains(where: name.hasPrefix) else { continue }
			for key in ["require", "require-dev", "suggest"] {
				if let used = package[key] as? [String: Any], used.keys.contains(where: { $0.hasPrefix("latte/") || ["nette/application", "nette/nette"].contains($0) }) { return nil }
			}
		}
		var result = Found()
		for (path, symbols) in navigation.index.allSymbols() where path.hasPrefix("vendor/")
			&& symbols.contains(where: { $0.members.contains { $0.kind == .method && $0.name == "getFilters" } }) { read(php: path, into: &result) }
		return Set(result.filters.map { $0.name.lowercased() })
	}
}

private nonisolated extension PHPDefinition {
	/// The functions a callback names: `[Filters::class, 'money']`, `[$this, 'money']`, `'Filters::money'`, `$filters->money(...)`.
	mutating func functions(givenBy node: Int) -> [PHPIndex.Declaration] {
		let start = Int(tree.nodes[node].firstToken)
		moveTo(start)
		if tree.nodes[node].kind == .arrayLiteral {
			let parts = tree.children(of: node).compactMap { tree.children(of: $0).last ?? $0 }
			guard parts.count == 2, let name = key(parts[1]) else { return [] }
			var classes = key(parts[0]).map { [$0] } ?? []
			if tree.nodes[parts[0]].kind == .classConstFetch, let named = tree.children(of: parts[0]).first {
				let written = tree.text(of: named)
				classes = ["self", "static"].contains(written.lowercased()) ? enclosingType().map { [$0.name] } ?? [] : classNames(written)
			} else if classes.isEmpty {
				classes = type(of: parts[0], before: start).classes
			}
			return search(name, [.method], in: lookup(classes))
		}
		if let text = key(node), case let parts = text.components(separatedBy: "::"), parts.count == 2 { return search(parts[1], [.method], in: lookup([parts[0]])) }
		return callables(in: node, before: start).compactMap { if case .declared(let function) = $0 { function } else { nil } }
	}
}
