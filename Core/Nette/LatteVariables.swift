/// Finds everything that names a variable of templates: where presenters, controls and other code give and read it,
/// `name:` of `{include}` and the templates that get it. One that only a template has, as in `{foreach}`, stays inside.
nonisolated final class LatteVariables {
	typealias Place = LatteNavigation.Target

	/// Names that Latte and Nette give.
	static let given: Set<String> = ["this", "user", "control", "presenter", "flashes", "basePath", "baseUrl", "form", "iterator"]

	/// What is given to a template.
	private struct Frame {
		var places: Set<Place> = []
		/// Given by actions that may show the template.
		var loose: Set<Place> = []
		/// Named by a class or `compact()`.
		var fixed: Set<Place> = []
		/// Values whose names are written nowhere.
		var unknown = 0
	}

	private enum Start {
		case template(String, Int)
		case label(Place, in: String)
		case code(Place)
	}

	let name: String
	private let owners: LatteOwners
	private let start: Start
	private var navigation: LatteNavigation { owners.navigation }
	private let bytes: [UInt8]
	private var frames: [String: Frame] = [:]
	private var readings: [String: LatteScopes?] = [:]
	private var mentioning: [String: Bool] = [:]

	/// Nil when the place names no variable of a template.
	init?(at offset: Int, source: [UInt8], path: String, owners: LatteOwners) {
		var word = offset..<offset
		while word.lowerBound > 0, PHPCompletion.isWord(source[word.lowerBound - 1]) { word = word.lowerBound - 1..<word.upperBound }
		while word.upperBound < source.count, PHPCompletion.isWord(source[word.upperBound]) { word = word.lowerBound..<word.upperBound + 1 }
		if word.isEmpty, offset < source.count, source[offset] == UInt8(ascii: "$") {
			word = offset + 1..<offset + 1
			while word.upperBound < source.count, PHPCompletion.isWord(source[word.upperBound]) { word = word.lowerBound..<word.upperBound + 1 }
		}
		guard !word.isEmpty else { return nil }
		name = String(decoding: source[word], as: UTF8.self)
		bytes = Array(source[word])
		self.owners = owners
		if path.hasSuffix(".latte") {
			if word.lowerBound > 0, source[word.lowerBound - 1] == UInt8(ascii: "$") {
				guard let template = owners.template(path)?.template, LatteScopes(name, source, template).all.contains(word),
				      // Properties of the class in `{templateType}` are renamed as such.
				      !PHPUsages.contains(source, Array("{templateType".utf8)) || LatteCode(template: source, index: owners.navigation.index).bound[name] == nil else { return nil }
				start = .template(path, word.lowerBound)
			} else {
				guard let tag = owners.template(path)?.template.tags.first(where: { !$0.closing && $0.arguments.contains(word.lowerBound) }), let inclusion = LatteBlocks.inclusion(tag, source),
				      LatteCode.labels(in: tag.arguments, of: source).contains(word), let file = inclusion.file.flatMap({ owners.navigation.file($0.text, from: path) }) else { return nil }
				start = .label(Place(path, word), in: file)
			}
		} else {
			guard path.hasSuffix(".php"), PHPUsages.contains(source, Array("emplate".utf8)) || PHPUsages.contains(source, Array("render".utf8)) else { return nil }
			start = .code(Place(path, word))
		}
	}

	// MARK: Answers

	/// Nil when it is not given to a template by the code asked in.
	func rename() throws -> LatteRename? {
		var places: Set<Place> = [], templates: Set<String> = []
		switch start {
		case .template(let path, let at):
			guard let scopes = scopes(of: path) else { return nil }
			if let define = scopes.defines.first(where: { $0.range.contains(at) }) { return rename(parameterOf: define, scopes, path) }
			let frame = frame(of: path), isGiven = !frame.places.isEmpty || !frame.loose.isEmpty || !frame.fixed.isEmpty || frame.unknown > 0
			if !scopes.isFree || !isGiven && !scopes.bindings.isEmpty { return rename(in: path, scopes, at) }
			if !isGiven, Self.given.contains(name) { throw PHPRename.Refusal.reserved }
			// Nothing that can change would give it any more.
			if frame.places.isEmpty, frame.loose.isEmpty, !frame.fixed.isEmpty { throw PHPRename.Refusal.unknown }
			templates = [path]
			places = frame.places
		case .label(let place, let file):
			places = [place]
			if scopes(of: file)?.isFree == true {
				templates = [file]
				places.formUnion(frame(of: file).places)
			}
		case .code(let place):
			guard isGiven(at: place) else { return nil }
			places = [place]
		}
		let sure = component(places, templates, isLoose: false), loose = component(sure.places, sure.templates, isLoose: true)
		var result = LatteRename(.variable, name)
		result.taken = Self.given
		for place in sure.places { result.add(place.range, in: place.path) }
		for template in sure.templates { add(template, to: &result, isSure: true) }
		for place in loose.places.subtracting(sure.places) { result.add(possible: place.range, in: place.path, .elsewhere) }
		for template in loose.templates.subtracting(sure.templates) { add(template, to: &result, isSure: false) }
		for template in sure.templates {
			let frame = frame(of: template)
			for place in frame.fixed { result.add(possible: place.range, in: place.path, .runTime) }
			result.hidden += frame.unknown + (frame.places.isEmpty && frame.loose.isEmpty && frame.fixed.isEmpty && frame.unknown == 0 ? 1 : 0)
		}
		for place in unknownPlaces() { result.add(possible: place.range, in: place.path, .unknownType) }
		readTaken(sure, into: &result)
		result.arrangePossible()
		return result
	}

	/// The places that `rename` changes or shows, in the order of the files.
	func usages() -> [PHPUsages.Usage] {
		guard let found = try? rename() else { return [] }
		let all = found.places.flatMap { path, ranges in ranges.map { PHPUsages.Usage(path: path, range: $0) } } + found.possible.map { PHPUsages.Usage(path: $0.path, range: $0.range) }
		return all.sorted { ($0.path, $0.range.lowerBound) < ($1.path, $1.range.lowerBound) }
	}

	// MARK: Inside a template

	/// One that the template makes itself, only as far as it reaches.
	private func rename(in path: String, _ scopes: LatteScopes, _ at: Int) -> LatteRename {
		var result = LatteRename(.variable, name)
		let region = scopes.isFree ? nil : scopes.region(around: at)
		for range in scopes.outer where region?.contains(range.lowerBound) != false { result.add(range, in: path) }
		if region == nil { addLabels(path, scopes, to: &result, isSure: true) }
		result.taken = ["this"]
		guard let (source, template) = owners.template(path) else { return result }
		for (other, ranges) in LatteScopes.names(source, template) where other != name {
			// The same name in another loop is another variable.
			if region.map({ region in ranges.contains { region.contains($0.lowerBound) } }) != false || LatteScopes(other, source, template).isFree { result.taken.insert(other) }
		}
		return result
	}

	/// `{define card, $name}` with the places that call it by the name.
	private func rename(parameterOf define: LatteScopes.Define, _ scopes: LatteScopes, _ path: String) -> LatteRename {
		var result = LatteRename(.variable, name)
		result.taken = ["this"]
		for range in scopes.all where define.range.contains(range.lowerBound) { result.add(range, in: path) }
		if let (source, template) = owners.template(path) {
			for (other, ranges) in LatteScopes.names(source, template) where other != name && ranges.contains(where: { define.range.contains($0.lowerBound) }) { result.taken.insert(other) }
		}
		for file in navigation.files.sorted() where file.hasSuffix(".latte") {
			guard let source = navigation.read(file), PHPUsages.contains(source, bytes), PHPUsages.contains(source, Array(define.name.utf8)), let template = owners.template(file)?.template else { continue }
			for tag in template.tags where !tag.closing {
				guard let inclusion = LatteBlocks.inclusion(tag, source), inclusion.block?.withoutHash.text == define.name else { continue }
				for label in LatteCode.labels(in: tag.arguments, of: source) where source[label].elementsEqual(bytes) {
					if file == path { result.add(label, in: file) } else { result.add(possible: label, in: file, .elsewhere) }
				}
			}
		}
		result.arrangePossible()
		return result
	}

	private func scopes(of path: String) -> LatteScopes? {
		if let known = readings[path] { return known }
		var result: LatteScopes?
		if let source = navigation.read(path), PHPUsages.contains(source, bytes), let template = owners.template(path)?.template {
			let scopes = LatteScopes(name, source, template)
			if !scopes.all.isEmpty { result = scopes }
		}
		readings[path] = .some(result)
		return result
	}

	/// All of it changes, as a loop may leave its value behind.
	private func add(_ path: String, to result: inout LatteRename, isSure: Bool) {
		guard let scopes = scopes(of: path) else { return }
		for range in scopes.outer {
			// The blocks of `{embed}` see what the other file has.
			if isSure, !scopes.embeds.contains(where: { $0.contains(range.lowerBound) }) { result.add(range, in: path) } else { result.add(possible: range, in: path, .elsewhere) }
		}
		addLabels(path, scopes, to: &result, isSure: isSure)
	}

	/// `{include card, name: 1}` of a block in the template that reads the variable without declaring it.
	private func addLabels(_ path: String, _ scopes: LatteScopes, to result: inout LatteRename, isSure: Bool) {
		guard let (source, template) = owners.template(path) else { return }
		let own = Set(template.tags.filter { !$0.closing && ["block", "define", "snippet"].contains($0.name) }.compactMap { LatteNavigation.words(source[$0.arguments]).first?.withoutHash.text })
		for tag in template.tags where !tag.closing {
			guard let inclusion = LatteBlocks.inclusion(tag, source), inclusion.file == nil, let block = inclusion.block?.withoutHash.text, !scopes.defines.contains(where: { $0.name == block }) else { continue }
			for label in LatteCode.labels(in: tag.arguments, of: source) where source[label].elementsEqual(bytes) {
				if isSure, own.contains(block) { result.add(label, in: path) } else { result.add(possible: label, in: path, .elsewhere) }
			}
		}
	}

	/// Names that would mix with the new one.
	private func readTaken(_ found: (places: Set<Place>, templates: Set<String>), into result: inout LatteRename) {
		var templates = found.templates
		// Templates that get the value without reading it.
		for path in Set(found.places.map(\.path)) where path.hasSuffix(".php") { templates.formUnion(navigation.templates(of: path, action: nil).filter { !frame(of: $0).places.isDisjoint(with: found.places) }) }
		for path in templates {
			result.taken.formUnion(givenNames(path))
			if let (source, template) = owners.template(path) { result.taken.formUnion(LatteScopes.names(source, template).keys) }
		}
		result.taken.remove(name)
	}

	/// The names of everything a template is given.
	private func givenNames(_ path: String) -> Set<String> {
		var result: Set<String> = []
		for method in owners.methods(for: path) where method.isCertain { result.formUnion(owners.mentions(in: method.node, of: method.type.path).map(\.name)) }
		for render in owners.owners(of: path).renders {
			guard var finder = owners.finder(render.path) else { continue }
			result.formUnion(finder.variables(of: render).map(\.name))
		}
		for (file, offset) in owners.includers(of: path) {
			guard let (source, template) = owners.template(file), let tag = template.tags.first(where: { $0.range.lowerBound == offset }) else { continue }
			for label in LatteCode.labels(in: tag.arguments, of: source) { result.insert(String(decoding: source[label], as: UTF8.self)) }
		}
		return result
	}

	// MARK: What belongs together

	/// The templates that read a value from outside.
	private lazy var readers = navigation.files.filter { $0.hasSuffix(".latte") && scopes(of: $0)?.isFree == true }.sorted()

	private func component(_ places: Set<Place>, _ templates: Set<String>, isLoose: Bool) -> (places: Set<Place>, templates: Set<String>) {
		var found = places, used = templates, count = -1
		func given(_ path: String) -> Set<Place> { isLoose ? frame(of: path).places.union(frame(of: path).loose) : frame(of: path).places }
		for template in templates { found.formUnion(given(template)) }
		while count != found.count + used.count {
			count = found.count + used.count
			for template in readers where !used.contains(template) && !given(template).isDisjoint(with: found) {
				used.insert(template)
				found.formUnion(given(template))
			}
			for group in groups where !group.isDisjoint(with: found) { found.formUnion(group) }
		}
		return (found, used)
	}

	/// What the code of each action gives and reads, together with that of all actions.
	private lazy var groups: [Set<Place>] = {
		let files = navigation.files.filter { $0.hasSuffix(".php") && mayMention($0) }
		guard !files.isEmpty else { return [] }
		var result: [Set<Place>] = []
		for path in navigation.files.sorted() where path.hasSuffix("Presenter.php") || path.hasSuffix("Control.php") || files.contains(path) {
			var common: Set<Place> = [], actions: [String: Set<Place>] = [:]
			for type in owners.classes(in: path) where files.contains(type.path) {
				for method in owners.methods(of: type) {
					let places = mentions(in: method.node, of: type.path).places
					if let action = LatteOwners.action(ofMethod: method.name) { actions[action, default: []].formUnion(places) } else { common.formUnion(places) }
				}
			}
			for (action, views) in owners.views(of: path) {
				guard let own = actions[action] else { continue }
				for view in views { actions[view, default: []].formUnion(own) }
			}
			result += actions.values.filter { !$0.isEmpty }.map { $0.union(common) } + (common.isEmpty ? [] : [common])
		}
		return result
	}()

	private func mayMention(_ path: String) -> Bool {
		if let known = mentioning[path] { return known }
		let result = navigation.read(path).map { PHPUsages.contains($0, bytes) && PHPUsages.contains($0, Array("emplate".utf8)) } == true
		mentioning[path] = result
		return result
	}

	/// What a method does with the variable of `$this->template`.
	private func mentions(in method: Int, of path: String) -> (places: Set<Place>, fixed: Set<Place>) {
		let found = owners.mentions(in: method, of: path).filter { $0.name == name }
		return (Set(found.filter { !$0.isFixed }.map { Place(path, $0.range) }), Set(found.filter(\.isFixed).map { Place(path, $0.range) }))
	}

	private func frame(of path: String) -> Frame {
		if let known = frames[path] { return known }
		// Templates may include each other.
		frames[path] = Frame()
		var result = Frame()
		let found = owners.owners(of: path)
		if found.isWhole || found.isRendered || found.isShared {
			for method in owners.methods(for: path) where mayMention(method.type.path) {
				let mentions = mentions(in: method.node, of: method.type.path)
				if method.isCertain { result.places.formUnion(mentions.places) } else { result.loose.formUnion(mentions.places) }
				result.fixed.formUnion(mentions.fixed)
			}
			for render in owners.renders[path] ?? [] where render.kind != .own { read(render, into: &result) }
		}
		for (file, offset) in owners.includers(of: path) {
			guard let (source, template) = owners.template(file), let tag = template.tags.first(where: { $0.range.lowerBound == offset }) else { continue }
			if let label = LatteCode.labels(in: tag.arguments, of: source).first(where: { source[$0].elementsEqual(bytes) }) {
				result.places.insert(Place(file, label))
				continue
			}
			let outer = frame(of: file)
			// These two give only what they say.
			if ["sandbox", "embed"].contains(tag.name) {
				result.loose.formUnion(outer.places.union(outer.loose))
			} else {
				result.places.formUnion(outer.places)
				result.loose.formUnion(outer.loose)
				result.fixed.formUnion(outer.fixed)
				result.unknown += outer.unknown
			}
		}
		result.loose.subtract(result.places)
		frames[path] = result
		return result
	}

	/// What other code gives where it renders the template.
	private func read(_ render: LatteRender, into frame: inout Frame) {
		guard var finder = owners.finder(render.path) else { return }
		let found = finder.variables(of: render).filter { $0.name == name }, given = found.flatMap(\.places)
		if !found.isEmpty, given.isEmpty { frame.unknown += 1 }
		let own = given.filter { !$0.isFixed }
		for place in own { frame.places.insert(Place(place.path, Int(place.name.lowerBound)..<Int(place.name.upperBound))) }
		// The code may read what it has put there.
		var read: Set<Place> = []
		for range in finder.accesses(besides: own.filter { $0.path == render.path }.map(\.name), named: name) { read.insert(Place(render.path, range)) }
		frame.places.formUnion(read)
		for place in given where place.isFixed {
			let place = Place(place.path, Int(place.name.lowerBound)..<Int(place.name.upperBound))
			if !read.contains(place) { frame.fixed.insert(place) }
		}
	}

	private func isGiven(at place: Place) -> Bool {
		guard var finder = owners.finder(place.path) else { return false }
		for method in finder.tree.nodes.indices where finder.tree.nodes[method].kind == .method && mentions(in: method, of: place.path).places.contains(place) {
			// A template with a class of its own has properties.
			return finder.find(at: place.range.lowerBound).isEmpty
		}
		return finder.renders(of: navigation.files).contains { $0.render.kind != .own && frame(of: $0.template).places.contains(place) }
	}

	/// `$template->name` where nothing says whose template it is.
	private func unknownPlaces() -> [Place] {
		navigation.files.sorted().filter { $0.hasSuffix(".php") && mayMention($0) }.flatMap { path -> [Place] in
			guard let finder = owners.finder(path) else { return [] }
			let tree = finder.tree, rendered = finder.renders(of: navigation.files).compactMap { found in found.render.receiver.map { (found.render.node, $0) } }
			return tree.nodes.indices.filter { [.method, .function].contains(tree.nodes[$0].kind) }.flatMap { function -> [Place] in
				guard let body = tree.child(function, .block) else { return [] }
				let nodes = finder.nodes(below: body), names = finder.templateNames(nodes)
				return nodes.compactMap { node in
					guard tree.nodes[node].kind == .propertyFetch, let object = tree.children(of: node).first, let member = finder.memberName(of: node), member.text == name, !finder.isTemplate(object, names) else { return nil }
					let text = tree.text(of: object)
					guard text.lowercased().hasSuffix("template") || text.hasSuffix("Template()"), !rendered.contains(where: { $0 == (function, text) }) else { return nil }
					let place = finder.place(of: name, at: member.node)
					return Place(path, Int(place.lowerBound)..<Int(place.upperBound))
				}
			}
		}
	}
}

/// A place in PHP that gives or reads a variable of a template.
nonisolated struct TemplateMention {
	let name: String
	let range: Range<Int>
	/// A name in `compact()` is also that of a variable in the code.
	var isFixed = false
}

nonisolated extension PHPDefinition {
	/// Where a method gives or reads variables of `$this->template`.
	func templateMentions(in method: Int) -> [TemplateMention] {
		guard let body = tree.child(method, .block) else { return [] }
		let words = tree.tokens[Int(tree.nodes[body].firstToken)..<Int(tree.nodes[body].endToken)]
		guard words.contains(where: { $0.kind != .variable && !$0.isTrivia && ["template", "getTemplate", "createTemplate"].contains(tree.text(of: $0)) }) else { return [] }
		let nodes = nodes(below: body), names = templateNames(nodes)
		var result: [TemplateMention] = []
		func add(_ name: String, _ node: Int, isFixed: Bool = false) {
			let place = place(of: name, at: node)
			result.append(TemplateMention(name: name, range: Int(place.lowerBound)..<Int(place.upperBound), isFixed: isFixed))
		}
		for node in nodes where [.propertyFetch, .methodCall].contains(tree.nodes[node].kind) {
			guard let object = tree.children(of: node).first, isTemplate(object, names), let member = memberName(of: node) else { continue }
			if tree.nodes[node].kind == .propertyFetch {
				add(member.text, member.node)
				continue
			}
			let values = values(of: node)
			if member.text == "add", let first = values.first, let name = key(first) { add(name, first) }
			guard let given = member.text == "setParameters" ? values.first : ["render", "renderToString"].contains(member.text) ? values.dropFirst().first : nil else { continue }
			if tree.nodes[given].kind == .arrayLiteral {
				for element in tree.children(of: given) {
					let parts = tree.children(of: element)
					if parts.count == 2, let name = key(parts[0]) { add(name, parts[0]) }
				}
			} else if tree.nodes[given].kind == .call, tree.children(of: given).first.map(tree.text(of:)) == "compact" {
				for value in self.values(of: given) { if let name = key(value) { add(name, value, isFixed: true) } }
			}
		}
		return result
	}

	/// `$values['name']` and `$values->name` of the variables that have one of the places, in the same function.
	func accesses(besides places: [Range<Int32>], named name: String) -> [Range<Int>] {
		guard !places.isEmpty else { return [] }
		return tree.nodes.indices.filter { [.method, .function].contains(tree.nodes[$0].kind) }.flatMap { function -> [Range<Int>] in
			guard let body = tree.child(function, .block) else { return [] }
			let found = nodes(below: body).compactMap { node -> (object: String, place: Range<Int32>)? in
				let parts = tree.children(of: node)
				guard let object = parts.first, tree.nodes[object].kind == .variable else { return nil }
				switch tree.nodes[node].kind {
				case .propertyFetch: return memberName(of: node).flatMap { $0.text == name ? (tree.text(of: object), place(of: name, at: $0.node)) : nil }
				case .arrayAccess where parts.count == 2 && key(parts[1]) == name: return (tree.text(of: object), place(of: name, at: parts[1]))
				default: return nil
				}
			}
			let objects = Set(found.filter { places.contains($0.place) }.map(\.object))
			return found.filter { objects.contains($0.object) }.map { Int($0.place.lowerBound)..<Int($0.place.upperBound) }
		}
	}
}
