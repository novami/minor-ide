/// A value a presenter or control gives to its templates.
nonisolated struct LatteVariable: Sendable {
	struct Place: Sendable {
		let path: String
		let name: Range<Int32>
		/// What is given, as written.
		let value: String
		/// `ProductPresenter::renderShow()`
		let origin: String
		/// The name comes from a class, `compact()` or somewhere else, so it does not change alone.
		var isFixed = false
	}

	let name: String
	var type = PHPType()
	/// Empty for what Nette itself gives.
	var places: [Place] = []

	var declarations: [PHPIndex.Declaration] {
		places.map { .init(path: $0.path, symbol: PHPSymbol(kind: .property, name: name, nameRange: $0.name, range: $0.name)) }
	}

	/// Its type and what it is given where.
	var markup: Markup {
		let shown = places.prefix(3), written = type.withoutTemplates.text(static: "").map { ": " + $0 } ?? ""
		return Markup(blocks: [.code("$" + name + written, language: "php")] + shown.flatMap { [.plain($0.origin), .code($0.value, language: "php")] })
	}
}

/// The code behind a template: its presenters or control with their parents, or what else renders it, read from the current text.
nonisolated final class LatteOwners {
	struct Class {
		let path: String
		let symbol: PHPSymbol
		let node: Int
	}

	/// The presenters or controls of a template.
	struct Found {
		var owners: [(path: String, action: String?)] = []
		/// Rendered by the action of its name, not included by other templates.
		var isWhole = true
		/// A layout or a part that may belong to any presenter.
		var isShared = false
		/// Named by `setFile()` or `render()` of its presenter or control.
		var isRendered = false
		/// Code that is not a presenter or control of the template and renders it, as one that sends e-mails.
		var renders: [LatteRender] = []
	}

	private static let maxIncluders = 30
	private static let maxPresenters = 40
	/// The classes of a presenter up to those of Nette.
	private static let maxParents = 20
	private static let passing: Set<String> = ["include", "sandbox", "embed"]
	static let inclusions: Set<String> = ["include", "sandbox", "embed", "layout", "extends", "import"]

	let navigation: LatteNavigation
	private let database: PHPDatabase?
	/// The text of files that differ from what is indexed.
	private let unsaved: (String) -> [UInt8]?
	private var finders: [String: PHPDefinition] = [:]
	private var templates: [String: (source: [UInt8], template: LatteTemplate)] = [:]
	private var found: [String: Found] = [:]
	private var including: [String: [(path: String, offset: Int)]] = [:]
	private var given: [String: [LatteVariable]] = [:]
	private var inherited: [String: [Class]] = [:]
	private var shownViews: [String: [String: Set<String>]] = [:]
	private var named: [String: [TemplateMention]] = [:]
	private var forms: [LatteFields.Key: LatteFields.Form?] = [:]

	init(navigation: LatteNavigation, database: PHPDatabase? = nil, unsaved: @escaping (String) -> [UInt8]? = { _ in nil }) {
		self.navigation = navigation
		self.database = database
		self.unsaved = unsaved
	}

	// MARK: Files

	/// Ready to ask about the code of a PHP file.
	func finder(_ path: String) -> PHPDefinition? {
		if let known = finders[path] { return known }
		guard let source = navigation.read(path) else { return nil }
		var finder = PHPDefinition(index: navigation.index, path: path, unsaved: unsaved, tree: PHPParser.parse(source))
		finder.followsTraitUsers = true
		finder.database = database
		finder.parsed[path] = PHPSymbolCollector.symbols(in: finder.tree)
		finders[path] = finder
		return finder
	}

	func template(_ path: String) -> (source: [UInt8], template: LatteTemplate)? {
		if let known = templates[path] { return known }
		let read = navigation.read(path).map { ($0, LatteTemplate(source: $0)) }
		templates[path] = read
		return read
	}

	/// The templates that include this one, with the place of the tag.
	func includers(of path: String) -> [(path: String, offset: Int)] {
		if let known = including[path] { return known }
		let name = Array(LatteNavigation.name(path).utf8)
		let result = navigation.files.filter { $0.hasSuffix(".latte") && $0 != path }.sorted().flatMap { file -> [(path: String, offset: Int)] in
			guard let source = navigation.read(file), PHPUsages.contains(source, name), let template = template(file)?.template else { return [] }
			return template.tags.filter { tag in
				!tag.closing && Self.inclusions.contains(tag.name)
					&& LatteNavigation.words(source[tag.arguments]).contains { navigation.file($0.text, from: file) == path }
			}.map { (file, $0.range.lowerBound) }
		}
		including[path] = result
		return result
	}

	/// The places in PHP that render a template by the name of its file, by the template.
	private(set) lazy var renders: [String: [LatteRender]] = {
		var result: [String: [LatteRender]] = [:]
		for path in navigation.files.sorted() where path.hasSuffix(".php") {
			guard let source = navigation.read(path), PHPUsages.contains(source, Array(".latte".utf8)),
			      LatteRender.methods.contains(where: { PHPUsages.contains(source, Array($0.utf8)) }), let finder = finder(path) else { continue }
			for (template, render) in finder.renders(of: navigation.files) { result[template, default: []].append(render) }
		}
		return result
	}()

	/// Where PHP renders the template or one that includes it, when that is not told by its place.
	func renderers(of path: String) -> [LatteNavigation.Target] {
		let own = renders[path] ?? []
		return (own.isEmpty ? owners(of: path).renders : own).map { .init($0.path, $0.place) }
	}

	/// A form with all that is done with its fields.
	func form(_ key: LatteFields.Key) -> LatteFields.Form? {
		if let known = forms[key] { return known }
		let result = LatteFields.read(key, self)
		forms[key] = .some(result)
		return result
	}

	// MARK: Owners

	func owners(of path: String) -> Found {
		if let known = found[path] { return known }
		var result = Found(owners: navigation.owners(of: path))
		if !result.owners.contains(where: rendersItself) {
			// The presenter of the folder may have nothing to do with an e-mail in it.
			if let own = renders[path] {
				result.owners = []
				add(own, to: &result)
				result.isRendered = true
			}
			var queue = [path], seen: Set<String> = [path], next = 0
			while next < queue.count, seen.count < Self.maxIncluders {
				for includer in includers(of: queue[next]) where seen.insert(includer.path).inserted {
					result.isWhole = false
					let owners = navigation.owners(of: includer.path)
					if !owners.contains(where: rendersItself) {
						queue.append(includer.path)
						if let own = renders[includer.path] {
							add(own, to: &result)
							continue
						}
					}
					result.owners += owners.filter { new in !result.owners.contains { $0 == new } }
				}
				next += 1
			}
		}
		if result.owners.isEmpty, result.renders.isEmpty {
			// Beside the presenters of this folder and those below.
			var folder = LatteNavigation.folder(path)
			if LatteNavigation.name(folder) == "templates" { folder = LatteNavigation.folder(folder) }
			result.isShared = true
			result.owners = navigation.files.filter { $0.hasSuffix("Presenter.php") && (folder.isEmpty || $0.hasPrefix(folder + "/")) }
				.sorted().prefix(Self.maxPresenters).map { ($0, nil) }
		}
		found[path] = result
		return result
	}

	private func add(_ renders: [LatteRender], to result: inout Found) {
		result.isWhole = false
		for render in renders {
			guard render.kind == .own else {
				result.renders.append(render)
				continue
			}
			let owner = (path: render.path, action: Self.kind(ofMethod: render.function).map { String(render.function.dropFirst($0.count)) })
			if !result.owners.contains(where: { $0 == owner }) { result.owners.append(owner) }
		}
	}

	/// Whether an action or a control has the name of the template.
	func isFoundByName(_ path: String) -> Bool { navigation.owners(of: path).contains(where: rendersItself) }

	private func rendersItself(_ owner: (path: String, action: String?)) -> Bool {
		guard let action = owner.action else { return !owner.path.hasSuffix("Presenter.php") }
		return classes(in: owner.path).contains { type in
			type.symbol.members.contains { $0.kind == .method && ["render", "action"].contains(Self.kind(ofMethod: $0.name)) && Self.isMethod($0.name, of: action) }
		}
	}

	/// The class of the file with its parents and traits, without those of Nette.
	func classes(in path: String) -> [Class] {
		if let known = inherited[path] { return known }
		let result = readClasses(in: path)
		inherited[path] = result
		return result
	}

	private func readClasses(in path: String) -> [Class] {
		guard let finder = finder(path) else { return [] }
		var queue = (finder.parsed[path] ?? []).filter { $0.kind == .classType }.map { (path: path, symbol: $0) }
		var seen: Set<String> = [], result: [Class] = [], next = 0
		while next < queue.count, result.count < Self.maxParents {
			let (file, symbol) = queue[next]
			next += 1
			guard !Self.isNette(symbol.name), seen.insert(symbol.name.lowercased()).inserted, var finder = self.finder(file),
			      let node = finder.node(named: symbol.nameRange.lowerBound) else { continue }
			result.append(Class(path: file, symbol: symbol, node: node))
			queue += finder.lookup(symbol.traits + symbol.extends)
		}
		return result
	}

	/// Whether everything the class inherits is known.
	func knowsParents(of classes: [Class]) -> Bool {
		classes.allSatisfy { type in
			(type.symbol.traits + type.symbol.extends).allSatisfy { name in
				Self.isNette(name) || classes.contains { $0.symbol.name.lowercased() == name.lowercased() }
			}
		}
	}

	static func isNette(_ name: String) -> Bool { name.lowercased().hasPrefix("nette\\") }

	/// `render` of `renderShow`, nil for a method of no action.
	private static func kind(ofMethod name: String) -> String? {
		["render", "action", "handle"].first { name.hasPrefix($0) && name.count > $0.count }
	}

	private static func isMethod(_ name: String, of action: String) -> Bool {
		name.dropFirst("render".count).lowercased() == action.lowercased()
	}

	// MARK: Variables

	/// What a template gets. Of the actions only its own is read, unless it is a part of others.
	func variables(of path: String) -> [LatteVariable] {
		if let known = given[path] { return known }
		// Templates may include each other.
		given[path] = []
		let result = readVariables(of: path)
		given[path] = result
		return result
	}

	private func readVariables(of path: String) -> [LatteVariable] {
		let found = owners(of: path)
		var result: [String: LatteVariable] = [:]
		var used: [(name: String, count: Int)] = []
		func add(_ variable: LatteVariable) {
			result[variable.name, default: LatteVariable(name: variable.name)].type.add(variable.type)
			let known = result[variable.name]?.places ?? []
			result[variable.name]?.places += variable.places.filter { new in !known.contains { $0.path == new.path && $0.name == new.name } }
		}
		for owner in found.owners {
			for type in classes(in: owner.path) {
				if let at = used.firstIndex(where: { $0.name == type.symbol.name }) { used[at].count += 1 } else { used.append((type.symbol.name, 1)) }
			}
		}
		for method in methods(for: path) where method.isCertain {
			guard var finder = finder(method.type.path) else { continue }
			for variable in finder.givenVariables(in: method.node, origin: PHPDefinition.short(method.type.symbol.name) + "::" + method.name + "()") { add(variable) }
		}
		for render in found.renders {
			guard var finder = finder(render.path) else { continue }
			for variable in finder.variables(of: render) { add(variable) }
		}
		if !found.isWhole {
			let passed = passed(to: path)
			for name in passed.always { result[name] = nil }
			for variable in passed.variables { add(variable) }
		}
		guard !found.owners.isEmpty || found.renders.contains(where: { $0.kind == .nette }) else { return result.values.sorted { $0.name < $1.name } }
		// A layout sees what its presenters have in common.
		let own = found.isShared ? used.max { $0.count < $1.count }.map { [$0.name] } ?? [] : found.owners.compactMap { classes(in: $0.path).first?.symbol.name }
		var given: [String: PHPType] = [
			"user": PHPType(classes: ["Nette\\Security\\User"]), "control": PHPType(classes: PHPType.unique(own)),
			"flashes": PHPType(element: PHPType(classes: ["stdClass"])), "basePath": PHPType(), "baseUrl": PHPType(),
		]
		let presenters = own.filter { $0.hasSuffix("Presenter") }
		given["presenter"] = PHPType(classes: presenters.isEmpty ? ["Nette\\Application\\UI\\Presenter"] : PHPType.unique(presenters))
		if found.owners.isEmpty { given = given.filter { !["control", "presenter"].contains($0.key) } }
		for (name, type) in given where result[name] == nil { result[name] = LatteVariable(name: name, type: type) }
		return result.values.sorted { $0.name < $1.name }
	}

	/// A method of a presenter or control that may give values to a template.
	struct Method {
		let type: Class
		let name: String
		let node: Int
		/// False for actions that may show the template, as those of all presenters do for a layout.
		var isCertain = true
	}

	/// The methods that run before the template is shown.
	func methods(for path: String) -> [Method] {
		let found = owners(of: path), isLoose = found.isShared || !isFoundByName(path)
		var result: [Method] = [], done: [String: Int] = [:]
		for owner in found.owners {
			let views = views(of: owner.path)
			for type in classes(in: owner.path) {
				for (name, node) in methods(of: type) {
					var isCertain = true
					if let kind = Self.kind(ofMethod: name) {
						let own = found.owners.contains { $0.action.map { Self.isMethod(name, of: $0) || Self.action(ofMethod: name).flatMap { views[$0] }?.contains($0.lowercased()) == true } == true }
						if found.isShared || kind != "handle" && owner.action != nil && (found.isWhole || found.isRendered) && !own { isCertain = false }
					}
					guard isCertain || isLoose else { continue }
					let key = "\(type.path):\(node)"
					if let at = done[key] {
						if isCertain { result[at].isCertain = true }
					} else {
						done[key] = result.count
						result.append(Method(type: type, name: name, node: node, isCertain: isCertain))
					}
				}
			}
		}
		return result
	}

	func methods(of type: Class) -> [(name: String, node: Int)] {
		guard let tree = finder(type.path)?.tree, let body = tree.child(type.node, .classBody) else { return [] }
		return tree.children(of: body, .method).compactMap { method in tree.child(method, .name).map { (tree.text(of: $0), method) } }
	}

	/// The templates that actions choose by `$this->setView('default')`, all in lowercase.
	func views(of path: String) -> [String: Set<String>] {
		if let known = shownViews[path] { return known }
		var result: [String: Set<String>] = [:]
		for type in classes(in: path) {
			guard let source = navigation.read(type.path), PHPUsages.contains(source, Array("setView(".utf8)) || PHPUsages.contains(source, Array("changeAction(".utf8)), let finder = finder(type.path) else { continue }
			for (name, node) in methods(of: type) {
				guard let action = Self.action(ofMethod: name), let body = finder.tree.child(node, .block) else { continue }
				for call in finder.nodes(below: body) where finder.tree.nodes[call].kind == .methodCall && finder.tree.children(of: call).first.map(finder.tree.text(of:)) == "$this" {
					guard ["setView", "changeAction"].contains(finder.memberName(of: call)?.text), let view = finder.values(of: call).first.flatMap(finder.key) else { continue }
					result[action, default: []].insert(view.lowercased())
				}
			}
		}
		shownViews[path] = result
		return result
	}

	/// What a method does with the variables of `$this->template`.
	func mentions(in method: Int, of path: String) -> [TemplateMention] {
		let key = "\(path):\(method)"
		if let known = named[key] { return known }
		let result = finder(path)?.templateMentions(in: method) ?? []
		named[key] = result
		return result
	}

	/// The action a method belongs to, in lowercase. Nil for one that runs for all of them.
	static func action(ofMethod name: String) -> String? {
		kind(ofMethod: name).flatMap { $0 == "handle" ? nil : name.dropFirst($0.count).lowercased() }
	}

	/// What the templates that include this one give it by `{include 'file', name: $value}`, and what all of them do.
	private func passed(to path: String) -> (variables: [LatteVariable], always: Set<String>) {
		var result: [LatteVariable] = [], always: Set<String>?
		for includer in includers(of: path).prefix(Self.maxIncluders) {
			guard let (source, template) = template(includer.path), let tag = template.tags.first(where: { $0.range.lowerBound == includer.offset }),
			      Self.passing.contains(tag.name) else { continue }
			let at = tag.arguments.lowerBound
			// Most say nothing more than the file.
			guard source[tag.arguments].contains(UInt8(ascii: ",")) else {
				always = []
				continue
			}
			var given = variables(of: includer.path)
			let form = LatteForms(owners: self).type(at: at, source: source, path: includer.path)
			if !form.isEmpty { given.append(LatteVariable(name: "form", type: form)) }
			let code = LatteCode(template: source, index: navigation.index, at: at, given: given)
			var finder = PHPDefinition(index: navigation.index, path: includer.path, unsaved: unsaved, tree: PHPParser.parse(code.source))
			finder.bound = code.bound
			finder.given = code.given
			finder.database = database
			var names: Set<String> = []
			for (name, value) in code.parameters(in: tag.arguments) {
				let text = String(decoding: source[name], as: UTF8.self)
				names.insert(text)
				result.append(LatteVariable(name: text, type: code.type(of: value, &finder), places: [.init(
					path: includer.path, name: Int32(name.lowerBound)..<Int32(name.upperBound), value: String(decoding: source[value], as: UTF8.self),
					origin: LatteNavigation.name(includer.path)
				)]))
			}
			always = always?.intersection(names) ?? names
		}
		return (result, always ?? [])
	}
}

nonisolated extension PHPDefinition {
	/// The declaration whose name starts at the byte.
	func node(named start: Int32) -> Int? {
		let kinds: Set<PHPNodeKind> = [.classDeclaration, .traitDeclaration, .method, .function]
		return tree.nodes.indices.first { node in
			kinds.contains(tree.nodes[node].kind) && tree.child(node, .name).map { tree.tokens[Int(tree.nodes[$0].firstToken)].start } == start
		}
	}

	/// All nodes below, in the order of the code.
	func nodes(below node: Int) -> [Int] {
		var result: [Int] = [], stack = Array(tree.children(of: node).reversed())
		while let node = stack.popLast() {
			result.append(node)
			stack += tree.children(of: node).reversed()
		}
		return result
	}

	/// The type of an expression anywhere in the file.
	mutating func type(at node: Int) -> PHPType {
		let token = Int(tree.nodes[node].firstToken)
		moveTo(token)
		return type(of: node, before: token)
	}

	/// Gets ready to resolve the names at a token.
	mutating func moveTo(_ token: Int) {
		scope = PHPNameScope()
		readScope(before: token)
		locate(token)
		budget = 500
	}

	/// The name in `->name` and `->{'name'}`.
	func memberName(of access: Int) -> (text: String, node: Int)? {
		let children = tree.children(of: access)
		guard children.count > 1 else { return nil }
		return tree.nodes[children[1]].kind == .name ? (tree.text(of: children[1]), children[1]) : key(children[1]).map { ($0, children[1]) }
	}

	/// The place of a name or of the text inside quotes.
	func place(of name: String, at node: Int) -> Range<Int32> {
		let token = tree.tokens[Int(tree.nodes[node].firstToken)], start = token.start + (tree.nodes[node].kind == .literal ? 1 : 0)
		return start..<start + Int32(name.utf8.count)
	}

	/// The arguments without names, or with their names left out.
	func values(of call: Int) -> [Int] {
		guard let list = tree.child(call, .argumentList) else { return [] }
		return tree.children(of: list).compactMap { tree.nodes[$0].kind == .argument ? tree.children(of: $0).last : $0 }
	}

	/// A value given to a template, nil for a name that makes no variable.
	mutating func variable(_ name: String, at place: Int, _ value: Int, isElement: Bool = false, origin: String, isFixed: Bool = false) -> LatteVariable? {
		guard !name.isEmpty, name.first?.isNumber == false, name.utf8.allSatisfy(PHPCompletion.isWord), name != "this" else { return nil }
		var type = type(at: value)
		if isElement { type = PHPType(element: type) }
		let written = tree.text(of: value), text = String(written.prefix(200)) + (written.count > 200 ? " …" : "")
		return LatteVariable(name: name, type: type, places: [.init(path: path, name: self.place(of: name, at: place), value: text, origin: origin, isFixed: isFixed)])
	}

	/// What a method gives to `$this->template`, `$this->getTemplate()` or a variable with one of them. With a `receiver` only to that variable.
	mutating func givenVariables(in method: Int, origin: String, receiver: String? = nil) -> [LatteVariable] {
		guard let body = tree.child(method, .block) else { return [] }
		let words = tree.tokens[Int(tree.nodes[body].firstToken)..<Int(tree.nodes[body].endToken)]
		guard receiver != nil || words.contains(where: { $0.kind != .variable && !$0.isTrivia && ["template", "getTemplate", "createTemplate"].contains(tree.text(of: $0)) }) else { return [] }
		let nodes = nodes(below: body)
		let names = receiver.map { [$0] } ?? templateNames(nodes)
		var result: [LatteVariable] = []
		func isTemplate(_ node: Int) -> Bool { receiver.map { tree.text(of: node) == $0 } ?? self.isTemplate(node, names) }
		func add(_ name: String, at place: Int, _ value: Int, isElement: Bool = false) {
			if let variable = variable(name, at: place, value, isElement: isElement, origin: origin) { result.append(variable) }
		}
		func addAll(_ array: Int?) {
			guard let array, tree.nodes[array].kind == .arrayLiteral else { return }
			for element in tree.children(of: array) {
				let parts = tree.children(of: element)
				if parts.count == 2, let name = key(parts[0]) { add(name, at: parts[0], parts[1]) }
			}
		}
		for node in nodes {
			let parts = tree.children(of: node)
			switch tree.nodes[node].kind {
			case .assignment where parts.count == 2 && ["=", "??="].contains(operatorText(after: parts[0])):
				var target = parts[0], depth = 0
				while tree.nodes[target].kind == .arrayAccess, let array = tree.children(of: target).first {
					target = array
					depth += 1
				}
				guard tree.nodes[target].kind == .propertyFetch, let object = tree.children(of: target).first, isTemplate(object),
				      let name = memberName(of: target) else { continue }
				// Deeper ones say little about the whole.
				add(name.text, at: name.node, parts[1], isElement: depth > 0)
			case .methodCall:
				guard let object = parts.first, isTemplate(object), let name = memberName(of: node)?.text else { continue }
				let values = values(of: node)
				switch name {
				case "setParameters": addAll(values.first)
				case "render" where receiver == nil, "renderToString" where receiver == nil: addAll(values.dropFirst().first)
				case "add": if values.count > 1, let name = key(values[0]) { add(name, at: values[0], values[1]) }
				default: continue
				}
			default: continue
			}
		}
		return result
	}

	/// The variables that hold the template.
	func templateNames(_ nodes: [Int]) -> Set<String> {
		var names: Set<String> = []
		for node in nodes where tree.nodes[node].kind == .assignment {
			let parts = tree.children(of: node)
			if parts.count == 2, tree.nodes[parts[0]].kind == .variable, isTemplate(parts[1], names) { names.insert(tree.text(of: parts[0])) }
		}
		return names
	}

	func isTemplate(_ node: Int, _ names: Set<String>) -> Bool {
		switch tree.nodes[node].kind {
		case .variable: return names.contains(tree.text(of: node))
		case .parenthesized: return tree.children(of: node).first.map { isTemplate($0, names) } == true
		case .propertyFetch: return tree.children(of: node).first.map(tree.text(of:)) == "$this" && memberName(of: node)?.text == "template"
		case .methodCall:
			return tree.children(of: node).first.map(tree.text(of:)) == "$this" && ["getTemplate", "createTemplate"].contains(memberName(of: node)?.text)
		default: return false
		}
	}
}
