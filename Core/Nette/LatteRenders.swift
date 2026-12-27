/// A place in PHP that renders a template by the name of its file: `$latte->renderToString($file, $values)`
/// for an e-mail or PDF, or `$template->setFile($file)`.
nonisolated struct LatteRender {
	enum Kind {
		/// `$this->template`, which belongs to the presenter or control around.
		case own
		/// Made by a factory of Nette, which gives it `$user` and others.
		case nette
		/// The engine of Latte alone.
		case engine
	}

	static let methods: Set<String> = ["render", "renderToString", "setFile"]

	let path: String
	let kind: Kind
	/// The name of the function around and its node.
	let function: String
	let node: Int
	/// The variable that holds the template or engine.
	let receiver: String?
	/// What is given by the call.
	let parameters: Int?
	/// The name of the called method.
	let place: Range<Int>
}

nonisolated extension PHPDefinition {
	private static let unknown: Character = "\0", folder: Character = "\u{1}"
	private static let maxSteps = 8
	private static let maxCallers = 5

	// MARK: Files

	/// What the file renders of the project's templates.
	func renders(of files: Set<String>) -> [(template: String, render: LatteRender)] {
		var result: [(template: String, render: LatteRender)] = []
		for function in tree.nodes.indices where [.method, .function].contains(tree.nodes[function].kind) {
			guard let body = tree.child(function, .block), let name = tree.child(function, .name).map(tree.text(of:)) else { continue }
			let nodes = nodes(below: body)
			for call in nodes where tree.nodes[call].kind == .methodCall {
				guard let object = tree.children(of: call).first, let called = memberName(of: call), LatteRender.methods.contains(called.text) else { continue }
				let values = values(of: call)
				guard let first = values.first, let template = file(first, nodes, files) else { continue }
				let receiver = tree.nodes[object].kind == .variable && tree.text(of: object) != "$this" ? tree.text(of: object) : nil
				let made = receiver.map { self.values(givenTo: $0, nodes) } ?? [object]
				var kind = LatteRender.Kind.engine
				if made.contains(where: { isTemplate($0, []) }) {
					kind = .own
				} else if made.contains(where: { tree.nodes[$0].kind == .methodCall && memberName(of: $0)?.text == "createTemplate" }) {
					kind = .nette
				}
				let token = tree.tokens[Int(tree.nodes[called.node].firstToken)]
				result.append((template, LatteRender(path: path, kind: kind, function: name, node: function, receiver: receiver,
				                                     parameters: called.text == "setFile" ? nil : values.dropFirst().first, place: Int(token.start)..<Int(token.end))))
			}
		}
		return result
	}

	/// The template that a string at the byte `offset` names, with the expression around it.
	func template(namedAt offset: Int, _ files: Set<String>) -> String? {
		let around = tree.nodes.indices.filter { node in
			let first = Int(tree.nodes[node].firstToken), end = Int(tree.nodes[node].endToken)
			return first < end && Int(tree.tokens[first].start) <= offset && offset <= Int(tree.tokens[end - 1].end)
		}
		guard around.contains(where: { [.literal, .interpolatedString].contains(tree.nodes[$0].kind) }) else { return nil }
		// The widest one that says it: a part alone is less certain.
		return around.lazy.filter { [.literal, .interpolatedString, .binary, .call].contains(tree.nodes[$0].kind) }.compactMap { file($0, [], files) }.first
	}

	private func values(givenTo variable: String, _ nodes: [Int]) -> [Int] {
		nodes.compactMap { node in
			guard tree.nodes[node].kind == .assignment else { return nil }
			let parts = tree.children(of: node)
			return parts.count == 2 && tree.text(of: parts[0]) == variable ? parts[1] : nil
		}
	}

	/// The template that an expression names. By the end of its path when the folder is not known.
	private func file(_ node: Int, _ nodes: [Int], _ files: Set<String>) -> String? {
		let text = path(node, nodes, 0)
		guard text.hasSuffix(".latte") else { return nil }
		let isUnknown = text.contains(Self.unknown)
		if text.first == Self.folder, !isUnknown {
			return LatteNavigation.join(LatteNavigation.folder(path), String(text.dropFirst())).flatMap { files.contains($0) ? $0 : nil }
		}
		let rest = text.split(omittingEmptySubsequences: false) { $0 == Self.unknown || $0 == Self.folder }.last ?? ""
		// Half of a name says nothing.
		guard !isUnknown || rest.hasPrefix("/") else { return nil }
		let parts = rest.split(separator: "/").filter { $0 != "." }, written = parts[((parts.lastIndex(of: "..") ?? -1) + 1)...].joined(separator: "/")
		let found = files.filter { $0 == written || $0.hasSuffix("/" + written) }
		return found.count == 1 ? found.first : nil
	}

	/// The text of a path with marks for what is not known and for the folder of the file.
	private func path(_ node: Int, _ nodes: [Int], _ depth: Int) -> String {
		let unknown = String(Self.unknown), parts = tree.children(of: node)
		guard depth < Self.maxSteps else { return unknown }
		func inner(_ node: Int) -> String { path(node, nodes, depth + 1) }
		switch tree.nodes[node].kind {
		case .literal: return key(node) ?? unknown
		case .interpolatedString:
			let text = tree.text(of: node)
			guard text.hasPrefix("\""), !text.contains("\\") else { return unknown }
			return String(text.dropFirst().dropLast()).replacing(#/\{\$[^}]*\}|\$\w+(?:->\w+)?/#, with: unknown)
		case .parenthesized: return parts.first.map(inner) ?? unknown
		case .binary where parts.count == 2 && operatorText(after: parts[0]) == ".": return inner(parts[0]) + inner(parts[1])
		case .variable:
			let values = values(givenTo: tree.text(of: node), nodes)
			return values.count == 1 ? inner(values[0]) : unknown
		case .call:
			let values = values(of: node)
			switch parts.first.map(tree.text(of:)) {
			case "sprintf":
				guard let format = values.first.flatMap(key) else { return unknown }
				var rest = values.dropFirst()
				let pieces = format.components(separatedBy: "%s")
				return pieces.dropLast().reduce("") { $0 + $1 + (rest.popFirst().map(inner) ?? unknown) } + (pieces.last ?? "")
			case "dirname" where values.count == 1: return inner(values[0]) + "/.."
			default: return unknown
			}
		default: return tree.text(of: node) == "__DIR__" ? String(Self.folder) : unknown
		}
	}

	// MARK: Values

	/// What the template gets where it is rendered.
	mutating func variables(of render: LatteRender) -> [LatteVariable] {
		var result = render.receiver.map { givenVariables(in: render.node, origin: title(of: render.node), receiver: $0) } ?? []
		var seen: Set<Int> = []
		if let parameters = render.parameters { read(parameters, in: render.node, &seen, into: &result) }
		return result
	}

	/// `Mailer::send()`
	private func title(of function: Int) -> String {
		let name = tree.child(function, .name).map(tree.text(of:)) ?? "", at = tree.nodes[function].firstToken
		let owner = tree.nodes.indices.last { [.classDeclaration, .traitDeclaration].contains(tree.nodes[$0].kind) && tree.nodes[$0].firstToken <= at && at < tree.nodes[$0].endToken }
		return (owner.flatMap { tree.child($0, .name) }.map { tree.text(of: $0) + "::" } ?? "") + name + "()"
	}

	/// The variables that an array or object with values makes, also followed to where the function is called in the same file.
	private mutating func read(_ node: Int, in function: Int, _ seen: inout Set<Int>, into result: inout [LatteVariable]) {
		guard seen.count < 60, seen.insert(node).inserted else { return }
		let parts = tree.children(of: node), origin = title(of: function)
		switch tree.nodes[node].kind {
		case .parenthesized, .cast:
			if let value = parts.last { read(value, in: function, &seen, into: &result) }
			return
		case .binary where parts.count == 2 && ["+", "??"].contains(operatorText(after: parts[0])):
			for part in parts { read(part, in: function, &seen, into: &result) }
			return
		case .arrayLiteral:
			for element in parts {
				let pair = tree.children(of: element)
				if pair.count == 2, let name = key(pair[0]) {
					if let variable = variable(name, at: pair[0], pair[1], origin: origin) { result.append(variable) }
				} else if tree.text(of: element).hasPrefix("..."), let value = pair.last {
					read(value, in: function, &seen, into: &result)
				}
			}
			return
		case .call:
			let values = values(of: node)
			switch parts.first.map(tree.text(of:))?.lowercased() {
			case "compact":
				for value in values {
					guard let name = key(value), let variable = variable(name, at: value, value, origin: origin, isFixed: true) else { continue }
					let token = Int(tree.nodes[value].firstToken)
					moveTo(token)
					result.append(LatteVariable(name: name, type: type(ofVariable: name, before: token), places: variable.places))
				}
				return
			case "array_merge", "array_replace":
				for value in values { read(value, in: function, &seen, into: &result) }
				return
			default: break
			}
		case .variable where tree.text(of: node) != "$this":
			read(variable: tree.text(of: node), in: function, &seen, into: &result)
		default: break
		}
		// What only the type tells: the shape of an array and the public properties of an object.
		let type = type(at: node)
		for field in type.parts.flatMap(\.fields) where !result.contains(where: { $0.name == field.name }) && field.name.utf8.allSatisfy(PHPCompletion.isWord) {
			guard field.name.first?.isNumber == false else { continue }
			result.append(LatteVariable(name: field.name, type: field.type))
		}
		var types = lookup(type.classes), next = 0, visited: Set<String> = []
		while next < types.count, visited.count < Self.maxTypes {
			let (file, symbol) = types[next]
			next += 1
			guard visited.insert(symbol.name.lowercased()).inserted else { continue }
			for member in symbol.members where member.kind == .property && member.modifiers.isDisjoint(with: [.private, .protected, .static]) {
				guard !result.contains(where: { $0.name == member.name }) else { continue }
				let place = LatteVariable.Place(path: file, name: member.nameRange, value: "$" + member.name, origin: Self.short(symbol.name), isFixed: true)
				result.append(LatteVariable(name: member.name, type: member.type.withoutTemplates, places: [place]))
			}
			types += lookup(symbol.traits + symbol.extends)
		}
	}

	/// What the function puts into the variable, or gets in it.
	private mutating func read(variable name: String, in function: Int, _ seen: inout Set<Int>, into result: inout [LatteVariable]) {
		guard let body = tree.child(function, .block) else { return }
		let origin = title(of: function), nodes = nodes(below: body)
		for node in nodes where tree.nodes[node].kind == .assignment {
			let parts = tree.children(of: node)
			guard parts.count == 2, ["=", "??=", "+="].contains(operatorText(after: parts[0])) else { continue }
			let target = tree.children(of: parts[0])
			switch tree.nodes[parts[0]].kind {
			case .variable where tree.text(of: parts[0]) == name: read(parts[1], in: function, &seen, into: &result)
			case .arrayAccess where target.count == 2 && tree.text(of: target[0]) == name:
				if let key = key(target[1]), let variable = variable(key, at: target[1], parts[1], origin: origin) { result.append(variable) }
			case .propertyFetch where target.first.map(tree.text(of:)) == name:
				if let member = memberName(of: parts[0]) {
					let isDeclared = lookup(type(at: target[0]).classes).contains { $0.symbol.members.contains { $0.kind == .property && $0.name == member.text } }
					if let variable = variable(member.text, at: member.node, parts[1], origin: origin, isFixed: isDeclared) { result.append(variable) }
				}
			default: break
			}
		}
		// What the code reads from it is there too.
		for node in nodes where tree.nodes[node].kind == .propertyFetch && tree.children(of: node).first.map(tree.text(of:)) == name {
			guard let member = memberName(of: node), !result.contains(where: { $0.name == member.text }), let variable = variable(member.text, at: member.node, node, origin: origin, isFixed: true) else { continue }
			result.append(variable)
		}
		guard let list = tree.child(function, .parameterList), let called = tree.child(function, .name).map(tree.text(of:)),
		      let position = tree.children(of: list).firstIndex(where: { tree.child($0, .variable).map(tree.text(of:)) == name }) else { return }
		let parameter = PHPGenerics.Parameter(name: String(name.dropFirst()), position: position, isVariadic: false, type: PHPType())
		for call in calls(of: called).prefix(Self.maxCallers) {
			let at = tree.nodes[call].firstToken
			guard let argument = arguments(of: call, for: parameter).first, let caller = tree.nodes.indices.last(where: {
				[.method, .function].contains(tree.nodes[$0].kind) && tree.nodes[$0].firstToken <= at && at < tree.nodes[$0].endToken
			}) else { continue }
			read(argument, in: caller, &seen, into: &result)
		}
	}
}
