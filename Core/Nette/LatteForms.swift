/// A form as `createComponentName()` and the methods it calls build it.
nonisolated struct LatteForm {
	struct Field {
		let name: String
		/// `Text` of `addText()`.
		let kind: String
		/// The container it is in, empty when its name is not written out.
		let container: String?
		let target: LatteNavigation.Target
	}

	let name: String
	var types = PHPType()
	var fields: [Field] = []
	/// Texts in the methods that build it, a name may be given to a field from there.
	var texts: [String: [LatteNavigation.Target]] = [:]
	/// Whether no field could have been missed.
	var isComplete = true
}

/// The forms and components named in templates: `{form name}`, `{input name}`, `{control name}` and `n:name`.
nonisolated struct LatteForms {
	/// A name of a form, field or component in a template.
	struct Reference {
		enum Kind { case form, control, field, container }

		let kind: Kind
		let name: String
		let range: Range<Int>
	}

	/// A part of the template inside of a form or container. The name is nil when it is not written out.
	struct Scope {
		let name: String?
		let isForm: Bool
		let range: Range<Int>
	}

	private static let fields: Set<String> = ["input", "label", "inputError"]
	private static let maxMethods = 30

	let owners: LatteOwners
	private var navigation: LatteNavigation { owners.navigation }

	// MARK: Questions

	/// Where the form, field or component at the place is made.
	func definitions(at offset: Int, source: [UInt8], path: String) -> [LatteNavigation.Target] {
		let template = LatteTemplate(source: source)
		guard let reference = Self.references(in: template, source).first(where: { $0.range.lowerBound <= offset && offset <= $0.range.upperBound }) else { return [] }
		let found = owners.owners(of: path)
		if reference.kind == .form || reference.kind == .control { return factories(of: reference.name, found.owners).map(\.target) }
		let place = Self.place(offset, in: Self.scopes(of: template, source))
		for form in forms(at: place, path: path, found: found) {
			let fields = form.fields.filter { $0.name == reference.name && (reference.kind == .container) == ($0.kind == "Container") }
			let near = fields.filter { $0.container == place.container }
			let targets = (near.isEmpty ? fields : near).map(\.target)
			if !targets.isEmpty { return targets }
			if let named = form.texts[reference.name] { return named }
		}
		return []
	}

	/// The names of forms, components or fields that may be written at the place, nil when it is none of them.
	func proposals(at offset: Int, source: [UInt8], path: String) -> PHPProposals? {
		guard let (kind, _) = Self.typed(at: offset, in: source) else { return nil }
		let found = owners.owners(of: path)
		var result = PHPProposals(), seen: Set<String> = []
		func add(_ name: String, _ detail: String) {
			guard seen.insert(name).inserted else { return }
			result.items.append(PHPProposal(label: name, kind: .property, detail: detail, filterText: name, insertText: name))
		}
		if kind == .form || kind == .control {
			for owner in found.owners {
				for type in owners.classes(in: owner.path) {
					for method in type.symbol.members where method.kind == .method && method.name.hasPrefix("createComponent") && method.name.count > "createComponent".count {
						let isForm = method.type.classes.contains { $0.hasSuffix("Form") }
						if kind == .control || isForm || method.type.isEmpty {
							let rest = method.name.dropFirst("createComponent".count)
							add(rest.prefix(1).lowercased() + rest.dropFirst(), PHPDefinition.short(type.symbol.name))
						}
					}
				}
			}
			return result
		}
		let place = Self.place(offset, in: Self.scopes(of: LatteTemplate(source: source), source))
		for form in forms(at: place, path: path, found: found) {
			for field in form.fields where field.container == place.container && (kind == .container) == (field.kind == "Container") { add(field.name, field.kind) }
		}
		return result
	}

	/// The class of `$form` at the place.
	func type(at offset: Int, source: [UInt8], path: String) -> PHPType {
		let scopes = Self.scopes(of: LatteTemplate(source: source), source)
		guard scopes.contains(where: \.isForm) else { return PHPType() }
		var result = PHPType()
		for form in forms(at: Self.place(offset, in: scopes), path: path, found: owners.owners(of: path)) { result.add(form.types) }
		return result.isEmpty ? PHPType(classes: ["Nette\\Application\\UI\\Form"]) : result
	}

	/// Names of forms and fields that nothing makes, only where all of the code is known.
	func problems(source: [UInt8], path: String) -> [PHPInspection] {
		let template = LatteTemplate(source: source), references = Self.references(in: template, source)
		guard !references.isEmpty else { return [] }
		let found = owners.owners(of: path)
		guard !found.isShared, found.isWhole, !found.owners.isEmpty else { return [] }
		let scopes = Self.scopes(of: template, source), classes = found.owners.flatMap { owners.classes(in: $0.path) }
		guard owners.knowsParents(of: classes), !classes.contains(where: makesComponentsElsewhere) else { return [] }
		var forms: [String: LatteForm?] = [:]
		func form(_ name: String) -> LatteForm? {
			if let known = forms[name] { return known }
			let form = self.form(name, found.owners)
			forms[name] = .some(form)
			return form
		}
		return references.compactMap { reference in
			switch reference.kind {
			case .form, .control:
				return factories(of: reference.name, found.owners).isEmpty ? PHPInspection(kind: .unknownComponent, name: reference.name, range: reference.range) : nil
			case .container: return nil
			case .field:
				let place = Self.place(reference.range.lowerBound, in: scopes)
				guard place.isInForm, !place.isInContainer, let name = place.form, let form = form(name), form.isComplete, form.texts[reference.name] == nil,
				      !form.fields.contains(where: { $0.name == reference.name && $0.container == nil }), !changes(name, in: classes) else { return nil }
				return PHPInspection(kind: .unknownField, name: reference.name, range: reference.range, detail: name)
			}
		}
	}

	// MARK: Template

	private static func name(_ text: String) -> String? {
		// `gender:m` is a part of the field.
		let name = String(text.prefix { $0 != ":" })
		return !name.isEmpty && name.utf8.allSatisfy(PHPCompletion.isWord) ? name : nil
	}

	static func references(in template: LatteTemplate, _ source: [UInt8]) -> [Reference] {
		var result: [Reference] = []
		func add(_ kind: Reference.Kind, _ range: Range<Int>) {
			guard let word = LatteNavigation.words(source[range]).first, let name = name(word.text) else { return }
			result.append(Reference(kind: kind, name: name, range: word.start..<word.start + name.utf8.count))
		}
		for tag in template.tags where !tag.closing {
			switch tag.name {
			case "form", "formContext": add(.form, tag.arguments)
			case "control": add(.control, tag.arguments)
			case "formContainer": add(.container, tag.arguments)
			case let name where fields.contains(name): add(.field, tag.arguments)
			default: break
			}
		}
		for attribute in template.attributes where attribute.name == "name" {
			add(element(before: attribute.value.lowerBound, in: source).name == "form" ? .form : .field, attribute.value)
		}
		return result.sorted { $0.range.lowerBound < $1.range.lowerBound }
	}

	/// The HTML element whose attributes are at the place.
	static func element(before offset: Int, in source: [UInt8]) -> (name: String, start: Int) {
		guard let start = source[..<offset].lastIndex(of: UInt8(ascii: "<")) else { return ("", offset) }
		return (String(decoding: source[(start + 1)..<offset].prefix { PHPCompletion.isWord($0) }, as: UTF8.self).lowercased(), start)
	}

	static func scopes(of template: LatteTemplate, _ source: [UInt8]) -> [Scope] {
		var result: [Scope] = [], open: [LatteTemplate.Tag] = []
		func add(_ tag: LatteTemplate.Tag, _ end: Int) {
			let written = LatteNavigation.words(source[tag.arguments]).first.flatMap { name($0.text) }
			result.append(Scope(name: written, isForm: tag.name != "formContainer", range: tag.range.upperBound..<end))
		}
		let wanted: Set<String> = ["form", "formContext", "formContainer"]
		for tag in template.tags where !tag.void && (wanted.contains(tag.name) || tag.closing && tag.name.isEmpty || LatteTemplate.paired.contains(tag.name)) {
			if !tag.closing {
				open.append(tag)
			} else if let at = tag.name.isEmpty ? open.indices.last : open.lastIndex(where: { $0.name == tag.name }) {
				// Those inside may lack their closing tag while being written.
				for last in open[at...] where wanted.contains(last.name) { add(last, tag.range.lowerBound) }
				open.removeSubrange(at...)
			}
		}
		for tag in open where wanted.contains(tag.name) { add(tag, source.count + 1) }
		for attribute in template.attributes where attribute.name == "name" {
			let element = element(before: attribute.value.lowerBound, in: source)
			guard element.name == "form" else { continue }
			let written = LatteNavigation.words(source[attribute.value]).first.flatMap { name($0.text) }
			result.append(Scope(name: written, isForm: true, range: attribute.value.upperBound..<(LatteTemplate.find("</form", in: source, from: attribute.value.upperBound) ?? source.count + 1)))
		}
		return result
	}

	typealias Place = (isInForm: Bool, form: String?, isInContainer: Bool, container: String?)

	static func place(_ offset: Int, in scopes: [Scope]) -> Place {
		let around = scopes.filter { $0.range.contains(offset) }.sorted { $0.range.lowerBound < $1.range.lowerBound }
		let form = around.last(where: \.isForm)
		let container = around.first { !$0.isForm && $0.range.lowerBound >= form?.range.lowerBound ?? 0 }
		return (form != nil, form?.name, container != nil, container.map { $0.name ?? "" })
	}

	/// What is being written at the place, when it is such a name.
	private static func typed(at offset: Int, in source: [UInt8]) -> (kind: Reference.Kind, start: Int)? {
		guard offset >= 0, offset <= source.count else { return nil }
		var start = offset
		while start > 0, PHPCompletion.isWord(source[start - 1]) { start -= 1 }
		if start > 0, source[start - 1] == UInt8(ascii: "\"") || source[start - 1] == UInt8(ascii: "'") {
			if source[..<(start - 1)].suffix(7).elementsEqual("n:name=".utf8) {
				return (element(before: start, in: source).name == "form" ? .form : .field, start)
			}
			start -= 1
		}
		var end = start
		while end > 0, source[end - 1] == 0x20 { end -= 1 }
		guard end < start else { return nil }
		var from = end
		while from > 0, PHPCompletion.isWord(source[from - 1]) { from -= 1 }
		guard from > 0, source[from - 1] == UInt8(ascii: "{") else { return nil }
		switch String(decoding: source[from..<end], as: UTF8.self) {
		case "form", "formContext": return (.form, start)
		case "control": return (.control, start)
		case "formContainer": return (.container, start)
		case let name where fields.contains(name): return (.field, start)
		default: return nil
		}
	}

	// MARK: Code

	private typealias Factory = (type: LatteOwners.Class, method: PHPSymbol, target: LatteNavigation.Target)

	/// The methods that make the component, one for each presenter.
	private func factories(of name: String, _ all: [(path: String, action: String?)]) -> [Factory] {
		let wanted = "createcomponent" + name.lowercased()
		var seen: Set<LatteNavigation.Target> = []
		return all.compactMap { owner in
			for type in owners.classes(in: owner.path) {
				if let method = type.symbol.members.first(where: { $0.kind == .method && $0.name.lowercased() == wanted }) {
					return (type, method, .init(type.path, Int(method.nameRange.lowerBound)..<Int(method.nameRange.upperBound)))
				}
			}
			return nil
		}.filter { seen.insert($0.target).inserted }
	}

	/// The form around the place. In a part of other templates those around its tags, or all of the presenter.
	private func forms(at place: Place, path: String, found: LatteOwners.Found) -> [LatteForm] {
		names(at: place, path: path, found: found).names.compactMap { form($0, found.owners) }
	}

	/// The names of the forms around the place. Only guessed when nothing says which of the presenter it is.
	func names(at place: Place, path: String, found: LatteOwners.Found) -> (names: [String], isGuess: Bool) {
		if place.isInForm { return (place.form.map { [$0] } ?? [], false) }
		var names: [String] = []
		for includer in owners.includers(of: path) {
			guard let (source, template) = owners.template(includer.path) else { continue }
			if let name = Self.place(includer.offset, in: Self.scopes(of: template, source)).form, !names.contains(name) { names.append(name) }
		}
		let isGuess = names.isEmpty
		if isGuess {
			names = found.owners.flatMap { owners.classes(in: $0.path) }.flatMap(\.symbol.members)
				.filter { $0.kind == .method && $0.name.hasPrefix("createComponent") && $0.type.classes.contains { $0.hasSuffix("Form") } }
				.map { String($0.name.dropFirst("createComponent".count)) }
		}
		return (PHPType.unique(names), isGuess)
	}

	/// Several presenters may make a form of the name, each its own.
	private func form(_ name: String, _ all: [(path: String, action: String?)]) -> LatteForm? {
		let factories = factories(of: name, all)
		guard !factories.isEmpty else { return nil }
		var form = LatteForm(name: name)
		var reader = LatteFormReader(owners: owners, left: Self.maxMethods)
		for factory in factories {
			form.types.add(factory.method.type)
			reader.read(factory.method, in: factory.type.path)
		}
		form.fields = reader.fields
		form.texts = reader.texts
		form.isComplete = reader.isComplete
		return form
	}

	/// Whether components are also made by `createComponent($name)`, `addComponent()` or `$this['name'] = …`.
	private func makesComponentsElsewhere(_ type: LatteOwners.Class) -> Bool {
		if type.symbol.members.contains(where: { $0.kind == .method && $0.name.lowercased() == "createcomponent" }) { return true }
		guard let finder = owners.finder(type.path) else { return true }
		return finder.nodes(below: type.node).contains { node in
			let parts = finder.tree.children(of: node)
			switch finder.tree.nodes[node].kind {
			case .methodCall: return parts.first.map(finder.tree.text(of:)) == "$this" && finder.memberName(of: node)?.text == "addComponent"
			case .assignment:
				return parts.first.map { finder.tree.nodes[$0].kind == .arrayAccess && finder.tree.children(of: $0).first.map(finder.tree.text(of:)) == "$this" } == true
			default: return false
			}
		}
	}

	/// Whether the presenter works with the whole form elsewhere, where it may add to it: `$form = $this['name']`.
	private func changes(_ name: String, in classes: [LatteOwners.Class]) -> Bool {
		classes.contains { type in
			guard let finder = owners.finder(type.path) else { return true }
			let tree = finder.tree
			func isForm(_ node: Int) -> Bool {
				let parts = tree.children(of: node)
				guard let object = parts.first, tree.text(of: object) == "$this" else { return false }
				if tree.nodes[node].kind == .arrayAccess { return parts.count > 1 && finder.key(parts[1]) == name }
				return tree.nodes[node].kind == .methodCall && finder.memberName(of: node)?.text == "getComponent" && finder.values(of: node).first.flatMap(finder.key) == name
			}
			return finder.nodes(below: type.node).contains { node in
				let parts = tree.children(of: node)
				switch tree.nodes[node].kind {
				case .assignment: return parts.last.map(isForm) == true
				case .methodCall: return parts.first.map(isForm) == true && finder.memberName(of: node)?.text.hasPrefix("add") == true
				case .argumentList, .returnStatement: return parts.contains(where: isForm)
				default: return false
				}
			}
		}
	}
}

/// What the code does with the fields of a form besides making them.
nonisolated struct LatteFieldUses {
	struct Mention {
		let name: String
		let container: String?
		let place: LatteNavigation.Target
		var isSure = true
	}

	/// The form as in `$this['signInForm']`.
	let component: String
	/// The presenter or control that has the form, with its parents.
	let classes: [LatteOwners.Class]
	var mentions: [Mention] = []
	/// Where all values go somewhere at once, as to a table with columns of the same names.
	var whole: [LatteNavigation.Target] = []
	/// Where the name of a field is made when the code runs.
	var unnamed: [LatteNavigation.Target] = []
	/// The classes that Nette fills with the values.
	var mapped: Set<String> = []
}

/// Reads the fields from the methods that build a form. With `uses` also what is done with them.
nonisolated struct LatteFormReader {
	private enum Role: Equatable { case form, container(String), control, values(String?), mapped, other }

	/// `add…` methods that make no field.
	private static let others: Set<String> = [
		"addrule", "addcondition", "addconditionon", "addfilter", "adderror", "addgroup", "addprotection", "addattributes", "addclass", "addhtml",
	]
	private static let known: Set<String> = [
		"addtext", "addpassword", "addtextarea", "addemail", "addinteger", "addfloat", "adddate", "addtime", "adddatetime", "addcolor", "addupload", "addmultiupload",
		"addhidden", "addcheckbox", "addradiolist", "addcheckboxlist", "addselect", "addmultiselect", "addsubmit", "addbutton", "addimage", "addimagebutton", "addcontainer",
	]
	private static let forms: Set<String> = ["nette\\forms\\form", "nette\\application\\ui\\form", "nette\\forms\\container"]

	private let owners: LatteOwners
	private var left: Int
	private var seen: Set<String> = []
	private(set) var fields: [LatteForm.Field] = []
	private(set) var texts: [String: [LatteNavigation.Target]] = [:]
	private(set) var isComplete = true
	private(set) var uses: LatteFieldUses?
	/// Reading code that does not make the form. Only what is given to it or named as `$this['name']` counts, which needs no types.
	private var isApart = false
	/// Values whose use is known.
	private var handled: Set<LatteNavigation.Target> = []
	private var nodes: [Int] = []

	init(owners: LatteOwners, left: Int, uses: LatteFieldUses? = nil) {
		self.owners = owners
		self.left = left
		self.uses = uses
	}

	mutating func read(_ method: PHPSymbol, in path: String) { read(method, in: path) { _, _ in [:] } }

	/// The other methods of the presenter or control.
	mutating func readApart() {
		guard let uses else { return }
		isApart = true
		for type in uses.classes {
			guard let source = owners.navigation.read(type.path), PHPUsages.contains(source, Array(uses.component.utf8)) else { continue }
			let quoted = ["'", "\""].map { Array(($0 + uses.component + $0).utf8) }
			for method in type.symbol.members where method.kind == .method {
				let range = Int(method.range.lowerBound)..<min(Int(method.range.upperBound), source.count), body = Array(source[range])
				if quoted.contains(where: { PHPUsages.contains(body, $0) }) { read(method, in: type.path) }
			}
		}
	}

	/// `given` tells what is in the parameters.
	private mutating func read(_ method: PHPSymbol, in path: String, _ given: (inout PHPDefinition, [Int]) -> [String: Role]) {
		guard seen.insert("\(path):\(method.nameRange.lowerBound)").inserted else { return }
		left -= 1
		guard left > 0, var finder = owners.finder(path), let node = finder.node(named: method.nameRange.lowerBound),
		      let body = finder.tree.child(node, .block) else { return isComplete = false }
		let tree = finder.tree, nodes = finder.nodes(below: body), outer = self.nodes
		self.nodes = nodes
		defer { self.nodes = outer }
		var roles: [String: Role] = [:]
		for parameter in finder.nodes(below: node) where tree.nodes[parameter].kind == .parameter {
			guard let name = tree.child(parameter, .variable).map(tree.text(of:)) else { continue }
			finder.moveTo(Int(tree.nodes[parameter].firstToken))
			let type = tree.writtenType(of: parameter).resolved(in: finder.scope, owner: nil)
			roles[name] = type.isEmpty ? nil : !isApart && isForm(type, &finder) ? .form : .other
		}
		if uses != nil { roles.merge(given(&finder, Self.parameters(of: node, tree))) { $1 } }
		let closures = nodes.filter { [.closure, .arrowFunction].contains(tree.nodes[$0].kind) }.map { tree.nodes[$0].firstToken..<tree.nodes[$0].endToken }
		for node in nodes {
			if uses != nil { note(node, &roles, &finder) }
			switch tree.nodes[node].kind {
			case .returnStatement where !closures.contains { $0.contains(tree.nodes[node].firstToken) }:
				// One made by code that is not known.
				if let value = tree.children(of: node).first, role(of: value, roles, &finder) != .form { isComplete = false }
			case .assignment:
				let parts = tree.children(of: node)
				guard parts.count == 2 else { break }
				if tree.nodes[parts[0]].kind == .variable {
					roles[tree.text(of: parts[0])] = role(of: parts[1], roles, &finder)
				} else if tree.nodes[parts[0]].kind == .arrayAccess {
					let access = tree.children(of: parts[0])
					guard let object = access.first, tree.nodes[object].kind == .variable, let role = roles[tree.text(of: object)], role == .form else { break }
					if access.count > 1, let name = finder.key(access[1]) {
						add(name, "Control", nil, at: access[1], &finder)
					} else {
						isComplete = false
					}
				}
			case .literal:
				if let text = finder.key(node), !text.isEmpty, text.utf8.allSatisfy(PHPCompletion.isWord) {
					let place = finder.place(of: text, at: node)
					texts[text, default: []].append(.init(path, Int(place.lowerBound)..<Int(place.upperBound)))
				}
			case .name where ["onAnchor", "onRender", "monitor"].contains(tree.text(of: node)): isComplete = false
			case .methodCall, .staticCall, .call, .newExpression: call(node, roles, &finder)
			default: break
			}
		}
	}

	private mutating func add(_ name: String, _ kind: String, _ container: String?, at node: Int, _ finder: inout PHPDefinition) {
		let place = finder.place(of: name, at: node)
		fields.append(.init(name: name, kind: kind, container: container, target: .init(finder.path, Int(place.lowerBound)..<Int(place.upperBound))))
	}

	private mutating func call(_ node: Int, _ roles: [String: Role], _ finder: inout PHPDefinition) {
		let tree = finder.tree, values = finder.values(of: node)
		var receiver: Role?
		if tree.nodes[node].kind == .methodCall, let object = tree.children(of: node).first {
			receiver = role(of: object, roles, &finder)
			let name = finder.memberName(of: node)?.text ?? "", lowered = name.lowercased()
			if lowered.hasPrefix("add"), !(isApart && receiver == nil), !Self.others.contains(lowered), receiver == .form || receiver.map(isContainer) == true || receiver == nil && Self.known.contains(lowered) {
				var container: String?
				if case .container(let name) = receiver { container = name }
				let first = lowered == "addcomponent" ? values.dropFirst().first : values.first
				if let first, let field = finder.key(first), !field.isEmpty {
					add(field, String(name.dropFirst(3)), container, at: first, &finder)
				} else if container == nil {
					isComplete = false
					if let first {
						let place = target(first, finder)
						uses?.unnamed.append(place)
					}
				}
				return
			}
		}
		if uses != nil { follow(node, values, roles, &finder) }
		// Others may add to a form they get or give.
		let passes = values.contains { value in
			guard tree.nodes[value].kind == .variable, let role = roles[tree.text(of: value)] else { return false }
			return role == .form || isContainer(role)
		}
		if receiver == .form || receiver.map(isContainer) == true, !passes { return }
		if !passes {
			guard receiver != .control, !isApart, isForm(finder.type(at: node), &finder) else { return }
		}
		if tree.nodes[node].kind == .newExpression {
			let classes = finder.type(at: node).classes
			if passes || !classes.allSatisfy({ Self.forms.contains($0.lowercased()) }) { isComplete = false }
			return
		}
		let children = tree.children(of: node)
		guard let named = tree.nodes[node].kind == .call ? children.first : children.dropFirst().first, tree.nodes[named].kind == .name else { return isComplete = false }
		let token = Int(tree.nodes[named].firstToken)
		finder.moveTo(token)
		let found = finder.resolve(token: token)
		// What Nette does with a form adds nothing.
		if !found.isEmpty, found.allSatisfy({ owners.navigation.files.contains($0.path) == false && isNetteCode($0.path) }) { return }
		guard found.count == 1, let method = found.first, [.method, .function].contains(method.symbol.kind) else { return isComplete = false }
		read(method.symbol, in: method.path)
	}

	private func isNetteCode(_ path: String) -> Bool { path.contains("vendor/nette/") }

	private func isContainer(_ role: Role) -> Bool { if case .container = role { true } else { false } }

	/// What the value is for the form, nil when it is not known.
	private func role(of node: Int, _ roles: [String: Role], _ finder: inout PHPDefinition, depth: Int = 0) -> Role? {
		guard depth < 40 else { return nil }
		let tree = finder.tree, children = tree.children(of: node)
		if let uses, let found = usedRole(of: node, uses, roles, &finder, depth: depth) { return found }
		func inner(_ node: Int?) -> Role? { node.flatMap { role(of: $0, roles, &finder, depth: depth + 1) } }
		switch tree.nodes[node].kind {
		case .variable where tree.text(of: node) != "$this": return roles[tree.text(of: node)]
		case .parenthesized: return inner(children.first)
		case .assignment: return inner(children.last)
		case .arrayAccess:
			guard let object = inner(children.first), object == .form || isContainer(object) else { break }
			if isContainer(object) { return object }
			return .container(children.count > 1 ? finder.key(children[1]) ?? "" : "")
		case .methodCall:
			let name = finder.memberName(of: node)?.text.lowercased() ?? "", object = inner(children.first)
			if name == "addcontainer" {
				if let object, isContainer(object) { return object }
				return .container(finder.values(of: node).first.flatMap(finder.key) ?? "")
			}
			if object == .control { return .control }
			if let object, object == .form || isContainer(object) {
				if name.hasPrefix("set") { return object }
				if name.hasPrefix("add"), !Self.others.contains(name) { return .control }
			}
		default: break
		}
		if isApart { return .other }
		let type = finder.type(at: node)
		return type.classes.isEmpty ? nil : isForm(type, &finder) ? .form : .other
	}

	private func isForm(_ type: PHPType, _ finder: inout PHPDefinition) -> Bool {
		var names = type.classes.map { $0.lowercased() }, seen: Set<String> = []
		while let name = names.popLast(), seen.count < 30 {
			if Self.forms.contains(name) { return true }
			guard seen.insert(name).inserted else { continue }
			names += finder.lookup([name]).flatMap(\.symbol.extends).map { $0.lowercased() }
		}
		return false
	}
	// MARK: Uses

	private static func parameters(of function: Int, _ tree: PHPSyntaxTree) -> [Int] {
		tree.child(function, .parameterList).map { tree.children(of: $0).filter { tree.nodes[$0].kind == .parameter } } ?? []
	}

	private static func container(of role: Role) -> String?? {
		switch role {
		case .form: .some(nil)
		case .container(let name): .some(name)
		default: nil
		}
	}

	private static func isValues(_ role: Role?) -> Bool {
		switch role {
		case .values, .mapped: true
		default: false
		}
	}

	/// Without parentheses and casts.
	private static func bare(_ node: Int, _ tree: PHPSyntaxTree) -> Int {
		var node = node
		while [.parenthesized, .cast].contains(tree.nodes[node].kind), let inner = tree.children(of: node).last { node = inner }
		return node
	}

	private func target(_ node: Int, _ finder: PHPDefinition) -> LatteNavigation.Target {
		let tree = finder.tree, token = tree.nodes[node]
		return .init(finder.path, Int(tree.tokens[Int(token.firstToken)].start)..<Int(tree.tokens[Int(token.endToken) - 1].end))
	}

	/// The form as a component, and the values it gives.
	private func usedRole(of node: Int, _ uses: LatteFieldUses, _ roles: [String: Role], _ finder: inout PHPDefinition, depth: Int) -> Role? {
		let tree = finder.tree, children = tree.children(of: node)
		guard let object = children.first else { return nil }
		func isComponent(_ name: Int?) -> Role { name.flatMap(finder.key) == uses.component ? .form : .other }
		switch tree.nodes[node].kind {
		case .cast: return children.last.flatMap { role(of: $0, roles, &finder, depth: depth + 1) }.flatMap { Self.isValues($0) ? $0 : nil }
		case .arrayAccess:
			if tree.text(of: object) == "$this" { return isComponent(children.dropFirst().first) }
			guard case .values(let container) = role(of: object, roles, &finder, depth: depth + 1) else { return nil }
			return .values(container ?? children.dropFirst().first.flatMap(finder.key) ?? "")
		case .propertyFetch:
			guard let name = finder.memberName(of: node)?.text else { return nil }
			let role = role(of: object, roles, &finder, depth: depth + 1)
			if case .values(let container) = role { return .values(container ?? name) }
			return name == "values" ? role.flatMap(Self.container).map { .values($0) } : nil
		case .methodCall:
			let name = finder.memberName(of: node)?.text.lowercased() ?? ""
			if tree.text(of: object) == "$this" { return name == "getcomponent" ? isComponent(finder.values(of: node).first) : nil }
			guard ["getvalues", "getunsafevalues", "getuntrustedvalues"].contains(name), let role = role(of: object, roles, &finder, depth: depth + 1), let container = Self.container(of: role) else { return nil }
			return finder.values(of: node).first.map { className($0, &finder).isEmpty } == false ? .mapped : .values(container)
		default: return nil
		}
	}

	/// `Foo` of `Foo::class`, without those that take any name.
	private func className(_ node: Int, _ finder: inout PHPDefinition) -> [String] {
		let parts = finder.tree.children(of: node)
		guard finder.tree.nodes[node].kind == .classConstFetch, parts.count > 1, finder.tree.text(of: parts[1]).lowercased() == "class" else { return [] }
		finder.moveTo(Int(finder.tree.nodes[node].firstToken))
		return own(PHPType(classes: [finder.tree.text(of: parts[0])]).resolved(in: finder.scope, owner: nil), &finder)
	}

	private func own(_ type: PHPType, _ finder: inout PHPDefinition) -> [String] {
		finder.lookup(type.classes).map(\.symbol.name).filter { !["stdclass", "nette\\utils\\arrayhash"].contains($0.lowercased()) }
	}

	/// What Nette gives to `onSuccess` and the others: the form or button and the values, or only the values when the type says so.
	private mutating func handlerRoles(_ parameters: [Int], _ finder: inout PHPDefinition) -> [String: Role] {
		let tree = finder.tree
		var result: [String: Role] = [:]
		for (at, parameter) in parameters.prefix(2).enumerated() {
			guard let name = tree.child(parameter, .variable).map(tree.text(of:)) else { continue }
			finder.moveTo(Int(tree.nodes[parameter].firstToken))
			let type = tree.writtenType(of: parameter).resolved(in: finder.scope, owner: nil), classes = own(type, &finder)
			if at == 0 {
				if type.isEmpty || isForm(type, &finder) {
					result[name] = .form
					continue
				}
				if type.classes.contains(where: { $0.lowercased().hasPrefix("nette\\forms\\") }) {
					result[name] = .control
					continue
				}
			}
			uses?.mapped.formUnion(classes)
			result[name] = classes.isEmpty ? .values(nil) : .mapped
		}
		return result
	}

	/// Whether the expression starts with something of the form, which is told without its type.
	private func isKnown(_ node: Int, _ roles: [String: Role], _ finder: PHPDefinition) -> Bool {
		let tree = finder.tree
		var node = Self.bare(node, tree), last = node
		while [.propertyFetch, .arrayAccess, .methodCall].contains(tree.nodes[node].kind), let object = tree.children(of: node).first { (last, node) = (node, Self.bare(object, tree)) }
		guard tree.nodes[node].kind == .variable else { return false }
		let text = tree.text(of: node)
		if text == "$this" { return tree.nodes[last].kind == .arrayAccess || finder.memberName(of: last)?.text == "getComponent" }
		return roles[text].map { $0 != .other } == true
	}

	private mutating func note(_ node: Int, _ roles: inout [String: Role], _ finder: inout PHPDefinition) {
		let tree = finder.tree, parts = tree.children(of: node)
		switch tree.nodes[node].kind {
		case .parameter, .closureUse:
			for part in parts where tree.nodes[part].kind == .variable { handled.insert(target(part, finder)) }
		case .propertyFetch, .arrayAccess:
			guard let object = parts.first, isKnown(object, roles, finder), let role = role(of: object, roles, &finder) else { break }
			if Self.isValues(role) { handled.insert(target(Self.bare(object, tree), finder)) }
			let isFetch = tree.nodes[node].kind == .propertyFetch
			guard let (text, place) = isFetch ? finder.memberName(of: node).map({ ($0.text, $0.node) }) : parts.dropFirst().first.flatMap({ part in finder.key(part).map { ($0, part) } }) else { break }
			if case .values(let container) = role {
				mention(text, container, place, finder)
			} else if !isFetch, let container = Self.container(of: role) {
				mention(text, container, place, finder)
			}
		case .assignment where parts.count == 2:
			if tree.nodes[parts[0]].kind == .variable { handled.formUnion(parts.map { target(Self.bare($0, tree), finder) }) }
			if [.arrayLiteral, .listExpression].contains(tree.nodes[parts[0]].kind), case .values(let container) = role(of: parts[1], roles, &finder) {
				handled.insert(target(Self.bare(parts[1], tree), finder))
				for (key, _) in Self.elements(of: parts[0], tree) { if let key, let text = finder.key(key) { mention(text, container, key, finder) } }
			}
			if tree.nodes[parts[0]].kind == .arrayAccess { handler(parts[0], parts[1], &roles, &finder) }
		case .methodCall:
			guard let object = parts.first, isKnown(object, roles, finder), let method = finder.memberName(of: node), let role = role(of: object, roles, &finder), let container = Self.container(of: role), let value = finder.values(of: node).first else { break }
			switch method.text.lowercased() {
			case "getcomponent": if let text = finder.key(value) { mention(text, container, value, finder) }
			case "setmappedtype", "getvalues", "getunsafevalues", "getuntrustedvalues":
				let classes = className(value, &finder)
				uses?.mapped.formUnion(classes)
			case "setdefaults", "setvalues":
				if !defaults(value, container, roles, &finder) { addWhole(method.node, finder) }
			default: break
			}
		case .variable:
			let place = target(node, finder)
			if Self.isValues(roles[tree.text(of: node)]), !handled.contains(place) { uses?.whole.append(place) }
		default: break
		}
	}

	private mutating func mention(_ name: String, _ container: String?, _ node: Int, _ finder: PHPDefinition, isSure: Bool = true) {
		let place = finder.place(of: name, at: node)
		uses?.mentions.append(.init(name: name, container: container, place: .init(finder.path, Int(place.lowerBound)..<Int(place.upperBound)), isSure: isSure))
	}

	private mutating func addWhole(_ node: Int, _ finder: PHPDefinition) {
		let place = target(node, finder)
		uses?.whole.append(place)
	}

	private static func elements(of array: Int, _ tree: PHPSyntaxTree) -> [(key: Int?, value: Int)] {
		tree.children(of: array).compactMap { element in
			let parts = tree.nodes[element].kind == .arrayElement ? tree.children(of: element) : [element]
			return parts.last.map { (parts.count > 1 ? parts[0] : nil, $0) }
		}
	}

	/// What `setDefaults()` gets, false when its names are not written there.
	private mutating func defaults(_ value: Int, _ container: String?, _ roles: [String: Role], _ finder: inout PHPDefinition, isSure: Bool = true) -> Bool {
		let tree = finder.tree
		if tree.nodes[value].kind == .arrayLiteral {
			for (key, inner) in Self.elements(of: value, tree) {
				guard let key, let text = finder.key(key) else { continue }
				mention(text, container, key, finder, isSure: isSure)
				if container == nil, tree.nodes[inner].kind == .arrayLiteral { _ = defaults(inner, text, roles, &finder, isSure: isSure) }
			}
			return true
		}
		guard tree.nodes[value].kind == .variable else { return false }
		let variable = tree.text(of: value)
		// The variable itself is shown when it is not known.
		handled.insert(target(value, finder))
		var isWritten = Self.isValues(roles[variable])
		for node in nodes where tree.nodes[node].kind == .assignment {
			let parts = tree.children(of: node)
			guard parts.count == 2 else { continue }
			if tree.text(of: parts[0]) == variable, tree.nodes[parts[1]].kind == .arrayLiteral {
				isWritten = true
				_ = defaults(parts[1], container, roles, &finder, isSure: false)
			} else if tree.nodes[parts[0]].kind == .arrayAccess {
				let access = tree.children(of: parts[0])
				if access.count > 1, tree.text(of: access[0]) == variable, let text = finder.key(access[1]) { mention(text, container, access[1], finder, isSure: false) }
			}
		}
		if !isWritten { addWhole(value, finder) }
		return true
	}

	/// `$form->onSuccess[] = [$this, 'saved']`
	private mutating func handler(_ access: Int, _ value: Int, _ roles: inout [String: Role], _ finder: inout PHPDefinition) {
		let tree = finder.tree
		guard let event = tree.children(of: access).first, tree.nodes[event].kind == .propertyFetch, let name = finder.memberName(of: event)?.text,
		      ["onSuccess", "onValidate", "onSubmit", "onError", "onClick", "onInvalidClick"].contains(name), let object = tree.children(of: event).first,
		      let role = role(of: object, roles, &finder), role == .control || Self.container(of: role) != nil else { return }
		if [.closure, .arrowFunction].contains(tree.nodes[value].kind) {
			roles.merge(handlerRoles(Self.parameters(of: value, tree), &finder)) { $1 }
			return
		}
		var method: String?
		if tree.nodes[value].kind == .arrayLiteral {
			let parts = Self.elements(of: value, tree)
			if parts.count == 2, tree.text(of: parts[0].value) == "$this" { method = finder.key(parts[1].value) }
		} else if [.methodCall, .propertyFetch].contains(tree.nodes[value].kind), tree.children(of: value).first.map(tree.text(of:)) == "$this" {
			method = finder.memberName(of: value)?.text
		}
		guard let method, let found = self.method(method, finder.path) else { return }
		readFromForm(found, isApart: true) { reader, finder, parameters in reader.handlerRoles(parameters, &finder) }
	}

	private func method(_ name: String, _ path: String) -> (symbol: PHPSymbol, path: String)? {
		// A factory has methods of its own.
		let own = uses?.classes ?? []
		for type in own.contains(where: { $0.path == path }) ? own : owners.classes(in: path) {
			if let symbol = type.symbol.members.first(where: { $0.kind == .method && $0.name.lowercased() == name.lowercased() }) { return (symbol, type.path) }
		}
		return nil
	}

	/// A method that the form or its values come to, wherever it was found.
	private mutating func readFromForm(_ method: (symbol: PHPSymbol, path: String), isApart: Bool, _ given: (inout Self, inout PHPDefinition, [Int]) -> [String: Role]) {
		guard var finder = owners.finder(method.path), let node = finder.node(named: method.symbol.nameRange.lowerBound) else { return }
		let roles = given(&self, &finder, Self.parameters(of: node, finder.tree)), wasApart = self.isApart
		self.isApart = isApart
		read(method.symbol, in: method.path) { _, _ in roles }
		self.isApart = wasApart
	}

	/// The values given to other methods of the class.
	private mutating func follow(_ node: Int, _ values: [Int], _ roles: [String: Role], _ finder: inout PHPDefinition) {
		let tree = finder.tree
		guard [.methodCall, .staticCall].contains(tree.nodes[node].kind), let object = tree.children(of: node).first, ["$this", "self", "static", "parent"].contains(tree.text(of: object)),
		      let name = finder.memberName(of: node)?.text, let method = method(name, finder.path) else { return }
		let given = values.map { isKnown($0, roles, finder) ? role(of: $0, roles, &finder) : nil }
		guard given.contains(where: { $0 == .form || Self.isValues($0) }) else { return }
		for (value, role) in zip(values, given) where Self.isValues(role) { handled.insert(target(Self.bare(value, tree), finder)) }
		readFromForm(method, isApart: isApart) { _, finder, parameters in
			var result: [String: Role] = [:]
			for (parameter, role) in zip(parameters, given) where role == .form || Self.isValues(role) {
				if let name = finder.tree.child(parameter, .variable).map(finder.tree.text(of:)) { result[name] = role }
			}
			return result
		}
	}
}
