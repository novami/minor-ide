import Foundation

/// Finds everything that names an action of a presenter: `renderShow()` and `actionShow()` with their relatives, the
/// template `show.latte`, links in templates and PHP, and other text that may mean it. The same for a signal of
/// a presenter or component: `handleDelete()` and `delete!`, and for components: `createComponentGrid()` and `{control grid}`.
nonisolated struct LatteActions {
	enum Match { case all, some }

	/// Methods whose text is a link, and those that name an action of the presenter itself.
	static let linking: Set<String> = ["link", "lazyLink", "isLinkCurrent", "redirect", "redirectPermanent", "forward", "canonicalize"]
	private static let choosing: Set<String> = ["setView", "changeAction"]
	private static let tags: Set<String> = ["link", "plink", "ifCurrent"]

	typealias Target = LatteNavigation.Target
	typealias Link = LatteNavigation.Link

	/// The action, signal or component being renamed.
	struct Action {
		let name: String
		let role: LatteNavigation.Role
		var isSignal: Bool { role == .signal }
		var methods: Set<Target> = []
		var templates: Set<String> = []
		/// The files of the presenters and components that have it, and of those and their parents.
		var presenters: Set<String> = []
		var code: Set<String> = []

		var names: Set<String> { Set(presenters.filter { $0.hasSuffix("Presenter.php") }.map { String(LatteNavigation.name($0).dropLast("Presenter.php".count)) }) }
		var isDefault: Bool { name == "default" && role == .action }
		var isOfPresenter: Bool { presenters.contains { $0.hasSuffix("Presenter.php") } }
		var isOfComponent: Bool { presenters.contains { !$0.hasSuffix("Presenter.php") } }
	}

	let owners: LatteOwners
	let pages: LattePages
	var navigation: LatteNavigation { owners.navigation }

	init(owners: LatteOwners, pages: LattePages) {
		self.owners = owners
		self.pages = pages
	}

	// MARK: Questions

	/// Nil when the place names no action.
	func rename(at offset: Int, source: [UInt8], path: String) throws -> LatteRename? {
		if let (name, targets) = component(at: offset, source: source, path: path) { return try rename(targets, shown: name) }
		if path.hasSuffix(".latte") {
			let template = LatteTemplate(source: source)
			guard let word = Self.links(in: template, source).first(where: { $0.range.lowerBound <= offset && offset <= $0.range.upperBound }),
			      let link = Link(word), !link.action.isEmpty, link.action != "this", link.actionRange.lowerBound <= offset else { return nil }
			let targets = link.presenter == nil && link.isSignal ? owners.owners(of: path).owners.lazy.map { members(of: $0.path, link.action, .signal) }.first { !$0.isEmpty } ?? [] : navigation.targets(of: link, from: path)
			return try rename(targets, shown: link.action)
		}
		guard path.hasSuffix(".php") else { return nil }
		var word = offset..<offset
		while word.lowerBound > 0, PHPCompletion.isWord(source[word.lowerBound - 1]) { word = word.lowerBound - 1..<word.upperBound }
		while word.upperBound < source.count, PHPCompletion.isWord(source[word.upperBound]) { word = word.lowerBound..<word.upperBound + 1 }
		guard !word.isEmpty, let finder = owners.finder(path) else { return nil }
		if let (link, call) = Self.calls(in: finder).lazy.compactMap({ call in call.literals.lazy.compactMap { Self.link($0, in: finder) }.first { $0.actionRange == word }.map { ($0, call) } }).first {
			guard link.action != "this" else { return nil }
			let targets = link.presenter == nil && call.isOwn ? members(of: path, link.action, link.isSignal ? .signal : .action) : navigation.targets(of: link, from: path)
			return try rename(targets, shown: link.action)
		}
		let name = String(decoding: source[word], as: UTF8.self)
		guard let called = LatteNavigation.called(by: name) else { return nil }
		var asked = finder
		let found = asked.find(at: offset).filter { $0.symbol.kind == .method && $0.symbol.name.lowercased() == name.lowercased() }
		// Nette calls only public actions and signals.
		guard !found.isEmpty, called.role == .component || found.allSatisfy({ $0.symbol.modifiers.isDisjoint(with: [.private, .protected]) }) else { return nil }
		return try rename(found.map { Target($0.path, Int($0.symbol.nameRange.lowerBound)..<Int($0.symbol.nameRange.upperBound)) }, shown: name)
	}

	/// Nil when the template is only a part of others.
	func rename(template: String) throws -> LatteRename? {
		guard let owner = navigation.owners(of: template).first(where: { $0.path.hasSuffix("Presenter.php") }), let name = owner.action, PHPRename.isIdentifier(name) else { return nil }
		let methods = members(of: owner.path, name, .action)
		let result = try rename(methods + [Target(template)], shown: LatteNavigation.name(template))
		// Without a method and links nothing says that it is an action.
		return methods.isEmpty && result?.places.isEmpty == true ? nil : result
	}

	func rename(_ targets: [Target], shown: String) throws -> LatteRename? {
		guard let action = action(targets) else { return nil }
		var result = LatteRename(.action, shown)
		result.action = action.name
		result.role = action.role
		result.templates = action.templates.sorted()
		for method in ([targets[0]] + action.methods.sorted { ($0.path, $0.range.lowerBound) < ($1.path, $1.range.lowerBound) }) where action.methods.contains(method) {
			let start = Int32(method.range.lowerBound)
			guard !result.methods.contains(where: { $0.places[method.path]?.contains { $0.lowerBound == start } == true }), let source = navigation.read(method.path) else { continue }
			let renamed = try PHPRename.prepare(at: method.range.lowerBound, source: source, path: method.path, index: navigation.index, files: navigation.files.sorted(), read: navigation.read)
			for (path, ranges) in renamed.places { for range in ranges { result.add(Int(range.upperBound) - action.name.utf8.count..<Int(range.upperBound), in: path) } }
			for place in renamed.possible { result.add(possible: Int(place.range.upperBound) - action.name.utf8.count..<Int(place.range.upperBound), in: place.path, place.reason) }
			result.hidden += renamed.hidden
			result.methods.append(renamed)
		}
		for presenter in action.presenters {
			result.taken.formUnion(owners.classes(in: presenter).flatMap(\.symbol.members).filter { $0.kind == .method }.compactMap { LatteNavigation.called(by: $0.name).flatMap { $0.role == action.role ? $0.name.lowercased() : nil } })
		}
		for template in action.templates {
			let lead = template.dropLast(action.name.count + ".latte".count)
			result.taken.formUnion(navigation.files.filter { $0.hasPrefix(lead) && $0.hasSuffix(".latte") }.map { $0.dropFirst(lead.count).dropLast(".latte".count).lowercased() })
		}
		if action.role == .component {
			readComponent(action, into: &result)
			result.arrangePossible()
			return result
		}
		for path in navigation.files.sorted() {
			if path.hasSuffix(".php") {
				readCode(path, action, into: &result)
			} else if path.hasSuffix(".latte") {
				readTemplate(path, action, into: &result)
			} else if PHPReading.isNEON(path), let source = navigation.read(path) {
				readText(source, path, action, into: &result)
			}
		}
		if action.isSignal { readQueries(action, into: &result) } else { readAddresses(action, into: &result) }
		result.arrangePossible()
		return result
	}

	// MARK: The action

	/// Follows it to every presenter and component that shares its methods. Nil when it belongs to none.
	private func action(_ targets: [Target]) -> Action? {
		guard let first = targets.first else { return nil }
		let name: String, role: LatteNavigation.Role
		if first.path.hasSuffix(".latte") {
			guard let action = navigation.owners(of: first.path).first(where: { $0.path.hasSuffix("Presenter.php") })?.action else { return nil }
			(name, role) = (action, .action)
		} else {
			guard let source = navigation.read(first.path), first.range.upperBound <= source.count else { return nil }
			let method = String(decoding: source[first.range], as: UTF8.self)
			guard let called = LatteNavigation.called(by: method) else { return nil }
			(name, role) = (called.name, called.role)
		}
		var result = Action(name: name, role: role), templates: Set<String> = []
		for target in targets { if target.path.hasSuffix(".latte") { templates.insert(target.path) } else { result.methods.insert(target) } }
		let all = role != .action ? components(naming: role.leads[0] + name) : navigation.files.filter { $0.hasSuffix("Presenter.php") }.sorted()
		result.presenters = Set(templates.flatMap { navigation.owners(of: $0).map(\.path) })
		for presenter in result.presenters { result.methods.formUnion(members(of: presenter, name, role)) }
		var count = -1
		while count != result.presenters.count {
			count = result.presenters.count
			for presenter in all where !result.presenters.contains(presenter) {
				let members = members(of: presenter, name, role)
				guard !result.methods.isDisjoint(with: members) else { continue }
				result.presenters.insert(presenter)
				result.methods.formUnion(members)
			}
		}
		guard !result.presenters.isEmpty else { return nil }
		if role == .action { result.templates = templates.union(result.presenters.flatMap { navigation.templates(of: $0, action: name) }) }
		result.code = Set(result.presenters.flatMap { owners.classes(in: $0).map(\.path) })
		return result
	}

	/// The presenters, and the controls and other components that have the method or a template beside.
	private func components(naming method: String) -> [String] {
		navigation.files.filter { path in
			guard path.hasSuffix(".php") else { return false }
			if path.hasSuffix("Presenter.php") || path.hasSuffix("Control.php") { return true }
			guard navigation.files.contains(path.dropLast("php".count) + "latte") || navigation.read(path).map({ PHPUsages.contains($0, Array(method.utf8)) }) == true else { return false }
			return owners.classes(in: path).contains { $0.symbol.extends.contains { $0.lowercased().hasPrefix("nette\\application\\") } }
		}.sorted()
	}

	/// The methods of an action, signal or component in the class of the file and its parents.
	func members(of presenter: String, _ action: String, _ role: LatteNavigation.Role) -> [Target] {
		let wanted = role.leads.map { ($0 + action).lowercased() }
		return owners.classes(in: presenter).flatMap { type in
			type.symbol.members.filter { $0.kind == .method && wanted.contains($0.name.lowercased()) }
				.map { Target(type.path, Int($0.nameRange.lowerBound)..<Int($0.nameRange.upperBound)) }
		}
	}

	/// Whether a link that says its presenter leads to the action.
	private func match(_ link: Link, from path: String, _ action: Action) -> Match? {
		guard link.isSignal == action.isSignal, link.presenter != nil, names(link, action) else { return nil }
		let targets = navigation.targets(of: link, from: path), hits = targets.filter { action.methods.contains($0) || action.templates.contains($0.path) }.count
		return hits == 0 ? nil : hits == targets.count ? .all : .some
	}

	/// Whether one without a presenter does in a template.
	private func match(own link: Link, in template: String, _ action: Action) -> Match? {
		guard link.isSignal == action.isSignal, names(link, action) else { return nil }
		let found = owners.owners(of: template), hits = found.owners.filter { action.presenters.contains($0.path) }.count
		return hits == 0 ? nil : hits == found.owners.count && !found.isShared ? .all : .some
	}

	private func names(_ link: Link, _ action: Action) -> Bool {
		link.action.isEmpty ? action.isDefault && link.presenter?.isEmpty == false : link.action.lowercased() == action.name.lowercased()
	}

	/// The name of a signal in a link to a component, `delete` in `grid-delete!`, also when the rest is made at run time.
	/// `files` are the classes the link starts from, empty when they are not known.
	private func signal(ofComponent word: LatteNavigation.Word, from files: [String], _ action: Action) -> (range: Range<Int>, match: Match)? {
		guard action.isSignal, action.isOfComponent else { return nil }
		let text = word.text.prefix { $0 != "#" && $0 != "?" }
		guard text.hasSuffix("-" + action.name + "!") else { return nil }
		let end = word.start + text.utf8.count - 1, range = end - action.name.utf8.count..<end
		let parts = text.dropLast(action.name.count + 2).split(separator: "-", omittingEmptySubsequences: false).map(String.init)
		guard !files.isEmpty, parts.allSatisfy(PHPRename.isIdentifier) else { return (range, .some) }
		let found = files.map { classes(ofComponent: parts, from: $0) }
		if found.contains(where: { $0 == nil }) { return (range, .some) }
		let hits = found.compactMap(\.self).filter { !$0.isDisjoint(with: action.presenters) }.count
		return hits == 0 ? nil : (range, hits == files.count ? .all : .some)
	}

	func mayName(_ source: [UInt8], _ action: Action) -> Bool { action.isDefault || PHPUsages.contains(source, Array(action.name.utf8)) }

	// MARK: Templates

	/// What `n:href`, `{link}`, `{plink}` and `{ifCurrent}` name.
	static func links(in template: LatteTemplate, _ source: [UInt8]) -> [LatteNavigation.Word] {
		template.attributes.filter { $0.name == "href" }.compactMap { LatteNavigation.words(source[$0.value]).first }
			+ template.tags.filter { !$0.closing && tags.contains($0.name) }.compactMap { LatteNavigation.words(source[$0.arguments]).first }
	}

	private func readTemplate(_ path: String, _ action: Action, into result: inout LatteRename) {
		guard let (source, template) = owners.template(path) else { return }
		for word in Self.links(in: template, source) {
			guard let link = Link(word) else {
				if let place = signal(ofComponent: word, from: owners.owners(of: path).owners.map(\.path), action) {
					add(place.range, in: path, place.match, into: &result)
				} else if word.text.contains("$"), mayMean(word.text, action) { result.add(possible: word.range, in: path, .runTime) }
				continue
			}
			if let match = link.presenter == nil ? match(own: link, in: path, action) : match(link, from: path, action) {
				add(link.actionRange, in: path, match, into: &result)
			}
		}
		if mayName(source, action) { readText(source, path, action, into: &result) }
	}

	func add(_ range: Range<Int>, in path: String, _ match: Match, into result: inout LatteRename) {
		if match == .all { result.add(range, in: path) } else { result.add(possible: range, in: path, .elsewhere) }
	}

	/// Whether a link made when the code runs may lead to the action: `'Other:' . $name` does not.
	private func mayMean(_ written: String, _ action: Action) -> Bool {
		guard written.contains("!") == action.isSignal else { return false }
		guard let colon = written.lastIndex(of: ":") else { return true }
		let presenter = written[..<colon].reversed().prefix { $0.isLetter || $0.isNumber || $0 == "_" }
		// A part of it may be a variable.
		if colon != written.startIndex, let before = written[..<colon].dropLast(presenter.count).last, "$}>%]".contains(before) { return true }
		return presenter.isEmpty || action.names.contains(String(presenter.reversed()))
	}

	// MARK: Text

	/// Links written as text in a template or NEON, also in `isLinkCurrent('Product:show')`.
	private func readText(_ source: [UInt8], _ path: String, _ action: Action, into result: inout LatteRename) {
		let name = Array(action.name.utf8), colon = UInt8(ascii: ":"), isTemplate = path.hasSuffix(".latte")
		func isQuote(_ at: Int) -> Bool { source.indices.contains(at) && (source[at] == UInt8(ascii: "'") || source[at] == UInt8(ascii: "\"")) }
		var ends = LattePages.places(of: name, in: source).filter { ($0.lowerBound == 0 || !PHPCompletion.isWord(source[$0.lowerBound - 1])) && ($0.upperBound == source.count || !PHPCompletion.isWord(source[$0.upperBound])) }
		if action.isDefault {
			for presenter in action.names { ends += LattePages.places(of: Array((presenter + ":").utf8), in: source).filter { isQuote($0.upperBound) }.map { $0.upperBound..<$0.upperBound } }
		}
		for place in ends where result.places[path]?.contains(where: { $0.lowerBound == Int32(place.lowerBound) }) != true {
			// What follows would make it another link or a part of a word.
			let next = place.upperBound < source.count ? source[place.upperBound] : 0, mark = UInt8(ascii: "!")
			if next == colon || next == UInt8(ascii: "-") || (next == mark) != action.isSignal { continue }
			var start = place.lowerBound
			while start > 0, PHPCompletion.isWord(source[start - 1]) || source[start - 1] == colon || source[start - 1] == UInt8(ascii: "/") { start -= 1 }
			let before = String(decoding: source[max(0, start - 20)..<start], as: UTF8.self).dropLast()
			let isLink = isTemplate && isQuote(start - 1) && Self.linking.contains { before.hasSuffix($0 + "(") }
			let end = place.upperBound + (action.isSignal ? 1 : 0)
			guard let link = Link(.init(text: String(decoding: source[start..<end], as: UTF8.self), start: start, quoted: false)) else { continue }
			// `isLinkCurrent('grid-delete!')`
			if action.isSignal, start > 0, source[start - 1] == UInt8(ascii: "-") {
				if action.isOfComponent, isQuote(end) { result.add(possible: place, in: path, .elsewhere) }
				continue
			}
			if link.presenter != nil {
				guard let match = match(link, from: path, action) else { continue }
				if isLink { add(place, in: path, match, into: &result) } else { result.add(possible: place, in: path, .text) }
			} else if start == place.lowerBound {
				if isLink {
					if let match = match(own: link, in: path, action) { add(place, in: path, match, into: &result) }
				} else if action.isSignal {
					if isQuote(start - 1), isQuote(end) { result.add(possible: place, in: path, .text) }
				} else if isTemplate ? isQuote(start - 1) && match(own: link, in: path, action) != nil : isAbout(action, source), asksForAction(place, source) {
					result.add(possible: place, in: path, .text)
				}
			}
		}
	}

	/// Whether the line around says that it is about an action, as `$this->getAction() === 'show'` or `'action' => 'show'`.
	private func asksForAction(_ place: Range<Int>, _ source: [UInt8]) -> Bool {
		let line = String(decoding: LattePages.line(around: place, in: source), as: UTF8.self)
		return line.contains(#/[aA]ction\b|[vV]iew\b/#)
	}

	/// Whether the file names a presenter of the action.
	private func isAbout(_ action: Action, _ source: [UInt8]) -> Bool { action.names.contains { PHPUsages.contains(source, Array($0.utf8)) } }

	/// `/product/show` in scripts, pages, routes and strings.
	private func readAddresses(_ action: Action, into result: inout LatteRename) {
		let end = Array(LatteRename.address(action.name).utf8), wanted = action.names.sorted().map { Array((LatteRename.address($0) + "/").utf8) + end }
		func isName(_ byte: UInt8) -> Bool { PHPCompletion.isWord(byte) || byte == UInt8(ascii: "-") }
		func read(_ path: String, _ source: [UInt8]) {
			for address in wanted {
				for place in LattePages.places(of: address, in: source) where place.lowerBound == 0 || !isName(source[place.lowerBound - 1]) {
					let rest = source[place.upperBound...]
					if let next = rest.first, isName(next) || rest.starts(with: Array(".latte".utf8)) { continue }
					if LattePages.isWritten(place, in: source) { result.add(possible: place.upperBound - end.count..<place.upperBound, in: path, .address) }
				}
			}
		}
		for path in navigation.files.sorted() { if let source = navigation.read(path) { read(path, source) } }
		for path in pages.files { if let source = pages.read(path) { read(path, source) } }
	}

	/// `do=delete` and `do=grid-delete` in addresses.
	private func readQueries(_ action: Action, into result: inout LatteRename) {
		let name = Array(action.name.utf8), parameter = Array("do=".utf8), dash = UInt8(ascii: "-")
		func isName(_ byte: UInt8) -> Bool { PHPCompletion.isWord(byte) || byte == dash }
		func read(_ path: String, _ source: [UInt8]) {
			guard PHPUsages.contains(source, parameter) else { return }
			for place in LattePages.places(of: name, in: source) where place.upperBound == source.count || !isName(source[place.upperBound]) {
				var start = place.lowerBound
				while start > 0, isName(source[start - 1]) { start -= 1 }
				guard start >= parameter.count, source[start - parameter.count..<start].elementsEqual(parameter),
				      start == parameter.count || !isName(source[start - parameter.count - 1]) else { continue }
				let isWhole = start == place.lowerBound
				guard isWhole ? action.isOfPresenter : action.isOfComponent && source[place.lowerBound - 1] == dash, LattePages.isWritten(place, in: source) else { continue }
				result.add(possible: place, in: path, .address)
			}
		}
		for path in navigation.files.sorted() { if let source = navigation.read(path) { read(path, source) } }
		for path in pages.files { if let source = pages.read(path) { read(path, source) } }
	}

	// MARK: PHP

	/// A call that takes a link or an action.
	struct Call {
		let receiver: String
		/// The strings the link may be, also from both sides of a condition.
		var literals: [Int] = []
		/// What is made when the code runs.
		var others: [Int] = []

		var isOwn: Bool { receiver == "$this" }
	}

	static func calls(in finder: PHPDefinition) -> [Call] {
		let tree = finder.tree
		return tree.nodes.indices.compactMap { node in
			guard tree.nodes[node].kind == .methodCall, let name = finder.memberName(of: node)?.text, linking.contains(name) || choosing.contains(name),
			      let object = tree.children(of: node).first else { return nil }
			let values = finder.values(of: node)
			// The first one may be the code of the answer: `redirect(301, 'Product:show')`.
			guard let value = values.first.flatMap({ finder.key($0).flatMap(Int.init) != nil ? values.dropFirst().first : $0 }) else { return nil }
			var result = Call(receiver: tree.text(of: object)), queue = [value]
			while let next = queue.popLast() {
				let parts = tree.children(of: next)
				switch tree.nodes[next].kind {
				case .literal: if finder.key(next) != nil { result.literals.append(next) }
				case .parenthesized: queue += parts
				case .ternary: queue += parts.count > 2 ? parts.dropFirst() : parts[...]
				case .binary where parts.count == 2 && finder.operatorText(after: parts[0]) == "??": queue += parts
				default: result.others.append(next)
				}
			}
			return result
		}
	}

	private static func link(_ literal: Int, in finder: PHPDefinition) -> Link? {
		finder.key(literal).flatMap { Link(.init(text: $0, start: Int(finder.place(of: $0, at: literal).lowerBound), quoted: true)) }
	}

	private func component(_ literal: Int, _ finder: PHPDefinition, _ owner: String?, _ action: Action) -> (range: Range<Int>, match: Match)? {
		finder.key(literal).flatMap { signal(ofComponent: .init(text: $0, start: Int(finder.place(of: $0, at: literal).lowerBound), quoted: true), from: owner.map { [$0] } ?? [], action) }
	}

	private func readCode(_ path: String, _ action: Action, into result: inout LatteRename) {
		guard let source = navigation.read(path) else { return }
		let calls = (Self.linking.union(Self.choosing)).contains { PHPUsages.contains(source, Array(($0 + "(").utf8)) }
		guard calls || mayName(source, action), let finder = owners.finder(path) else { return }
		var read: Set<Int> = []
		for call in calls ? Self.calls(in: finder) : [] {
			read.formUnion(call.literals)
			for literal in call.literals {
				if let place = component(literal, finder, call.isOwn ? path : nil, action) { add(place.range, in: path, place.match, into: &result) }
				guard let link = Self.link(literal, in: finder), link.isSignal == action.isSignal, names(link, action) else { continue }
				if link.presenter != nil {
					if let match = match(link, from: path, action) { add(link.actionRange, in: path, match, into: &result) }
				} else if call.isOwn, action.presenters.contains(path) {
					result.add(link.actionRange, in: path)
				} else if call.isOwn ? action.code.contains(path) : action.isSignal || call.receiver.contains("resenter") {
					result.add(possible: link.actionRange, in: path, .elsewhere)
				}
			}
			for value in call.others where call.isOwn || call.receiver.contains("resenter") || call.receiver.lowercased().contains("link") {
				let text = finder.tree.text(of: value), node = finder.tree.nodes[value]
				guard mayMean(text.trimmingCharacters(in: ["'", "\"", ")"]), action), node.endToken > node.firstToken else { continue }
				result.add(possible: Int(finder.tree.tokens[Int(node.firstToken)].start)..<Int(finder.tree.tokens[Int(node.endToken) - 1].end), in: path, .runTime)
			}
		}
		guard mayName(source, action) else { return }
		for literal in finder.tree.nodes.indices where finder.tree.nodes[literal].kind == .literal && !read.contains(literal) {
			if let place = component(literal, finder, nil, action) { result.add(possible: place.range, in: path, .text) }
			guard let link = Self.link(literal, in: finder), link.isSignal == action.isSignal, names(link, action) else { continue }
			if link.presenter != nil {
				if match(link, from: path, action) != nil { result.add(possible: link.actionRange, in: path, .text) }
			} else if action.isSignal {
				result.add(possible: link.actionRange, in: path, .text)
			} else if link.text == action.name, action.code.contains(path) || isAbout(action, source), asksForAction(link.actionRange, source) {
				result.add(possible: link.actionRange, in: path, .text)
			}
		}
	}
}
