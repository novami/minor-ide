/// Extracts the declarations of a file, including those nested in conditions and function bodies.
nonisolated public struct PHPSymbolCollector {
	private let tree: PHPSyntaxTree
	private var scope = PHPNameScope()
	private var symbols: [PHPSymbol] = []
	/// Templates and aliases of the type being read.
	private var typeNames: [String: PHPType] = [:]

	public static func symbols(in tree: PHPSyntaxTree) -> [PHPSymbol] {
		var collector = PHPSymbolCollector(tree: tree)
		collector.walk()
		return collector.symbols
	}

	/// Tokens that ask for all arguments of the function around them.
	private let readers: [Int32]

	private init(tree: PHPSyntaxTree) {
		self.tree = tree
		readers = tree.tokens.indices.filter { at in
			let token = tree.tokens[at]
			// `func_get_args`, `func_get_arg`, `func_num_args`, checked by length first: this runs for every indexed file.
			guard token.kind == .ident || token.kind == .name, (12...14).contains(token.end - token.start) else { return false }
			return ["func_get_args", "func_get_arg", "func_num_args"].contains(PHPNameScope.plain(tree.text(of: token)).lowercased())
		}.map(Int32.init)
	}

	/// Visits nodes in document order without recursion.
	private mutating func walk() {
		var stack = [0]
		while let index = stack.popLast() {
			guard tree.nodes.indices.contains(index) else { continue }
			switch tree.nodes[index].kind {
			case .namespace, .useDeclaration: scope.apply(index, of: tree)
			case .classDeclaration: addType(index, .classType)
			case .interfaceDeclaration: addType(index, .interfaceType)
			case .traitDeclaration: addType(index, .traitType)
			case .enumDeclaration: addType(index, .enumType)
			case .function:
				if let name = child(index, .name) {
					var function = symbol(.function, scope.qualified(tree.text(of: name)), name: name, node: index)
					describe(&function, index, owner: nil)
					function.arity = arity(of: index)
					symbols.append(function)
				}
			case .constDeclaration:
				for element in tree.children(of: index, .constElement) {
					guard let name = child(element, .name) else { continue }
					symbols.append(symbol(.constant, scope.qualified(tree.text(of: name)), name: name, node: element))
				}
			case .call:
				if let constant = definedConstant(index) { symbols.append(constant) }
			default: break
			}
			stack.append(contentsOf: tree.children(of: index).reversed())
		}
	}

	/// The constant made by `define('NAME', value)` with a plain string for its name.
	private func definedConstant(_ call: Int) -> PHPSymbol? {
		let children = tree.children(of: call)
		guard let callee = children.first, tree.nodes[callee].kind == .name,
		      tree.text(of: callee).drop(while: { $0 == "\\" }).lowercased() == "define",
		      let list = tree.child(call, .argumentList), let first = tree.children(of: list).first,
		      tree.nodes[first].kind == .literal else { return nil }
		let text = tree.text(of: first)
		guard text.count > 2, let quote = text.first, quote == "'" || quote == "\"", text.last == quote else { return nil }
		// A namespace separator is written twice in a string.
		let name = String(text.dropFirst().dropLast()).replacingOccurrences(of: "\\\\", with: "\\")
			.drop(while: { $0 == "\\" })
		guard !name.isEmpty, !name.contains(where: { $0 == "$" || $0 == "\n" }) else { return nil }
		var constant = symbol(.constant, String(name), name: first, node: call)
		// The name without its quotes.
		constant.nameRange = (constant.nameRange.lowerBound + 1)..<(constant.nameRange.upperBound - 1)
		return constant
	}

	// MARK: Types and members

	private mutating func addType(_ index: Int, _ kind: PHPSymbol.Kind) {
		guard let name = child(index, .name) else { return }
		var type = symbol(kind, scope.qualified(tree.text(of: name)), name: name, node: index)
		fill(&type, from: index)
		let attributes = tree.children(of: index, .attributeGroup).flatMap { tree.children(of: $0, .attribute) }
		if attributes.contains(where: { child($0, .name).map { PHPDefinition.short(tree.text(of: $0)) } == "AllowDynamicProperties" }) {
			type.modifiers.insert(.dynamicProperties)
		}
		symbols.append(type)
	}

	/// An anonymous class as a nameless type, for looking up its members.
	static func anonymousClass(at index: Int, of tree: PHPSyntaxTree, scope: PHPNameScope) -> PHPSymbol {
		var collector = PHPSymbolCollector(tree: tree)
		collector.scope = scope
		var type = PHPSymbol(kind: .classType, name: "", nameRange: 0..<0, range: 0..<0)
		collector.fill(&type, from: index)
		return type
	}

	/// Supertypes, traits and members of a class-like node.
	private mutating func fill(_ type: inout PHPSymbol, from index: Int) {
		type.extends = names(in: child(index, .extendsClause))
		type.implements = names(in: child(index, .implementsClause))
		let outer = typeNames
		let documentation = tree.documentation(of: index)
		let templates: [PHPGenerics.Template]
		(typeNames, templates) = PHPGenerics.names(in: documentation, suffix: "", scope: scope, owner: type)
		var ancestors = documentation?.ancestors ?? []
		// `@use` stands at the traits themselves.
		for use in child(index, .classBody).map({ tree.children(of: $0, .traitUse) }) ?? [] {
			ancestors += tree.documentation(of: use)?.ancestors ?? []
		}
		type.generics = PHPGenerics(templates: templates,
		                            ancestors: PHPType(parts: ancestors).resolved(in: scope, owner: type, names: typeNames).parts)
		defer {
			addDocumented(from: index, to: &type)
			typeNames = outer
		}
		for member in child(index, .classBody).map(tree.children(of:)) ?? [] {
			switch tree.nodes[member].kind {
			case .traitUse: type.traits += names(in: member)
			case .method: addMethod(member, to: &type)
			case .property: addProperties(member, to: &type)
			case .classConst:
				for element in tree.children(of: member, .constElement) {
					guard let constant = child(element, .name) else { continue }
					type.members.append(symbol(.classConstant, tree.text(of: constant), name: constant, node: member))
				}
			case .enumCase:
				if let constant = child(member, .name) {
					var value = symbol(.enumCase, tree.text(of: constant), name: constant, node: member)
					value.type = PHPType(classes: type.name.isEmpty ? [] : [type.name])
					type.members.append(value)
				}
			default: break
			}
		}
	}

	/// The properties of one declaration. Its type and doc comment are read once, however
	/// many properties it lists.
	private func addProperties(_ member: Int, to type: inout PHPSymbol) {
		let native = tree.writtenType(of: member).resolved(in: scope, owner: type)
		var named: [String: PHPType] = [:]
		var unnamed: PHPType?
		for tag in tree.documentation(of: member)?.variables ?? [] {
			let name = tag.name ?? ""
			if name.isEmpty, unnamed == nil {
				unnamed = native.refined(by: tag.type.resolved(in: scope, owner: type, names: typeNames))
			} else if !name.isEmpty, named[name] == nil {
				named[name] = native.refined(by: tag.type.resolved(in: scope, owner: type, names: typeNames))
			}
		}
		for element in tree.children(of: member, .propertyElement) {
			guard let variable = child(element, .variable) else { continue }
			var declared = property(variable, node: member)
			declared.type = named[declared.name] ?? unnamed ?? native
			type.members.append(declared)
		}
	}

	/// A method, plus the properties promoted from constructor parameters.
	private func addMethod(_ index: Int, to type: inout PHPSymbol) {
		guard let name = child(index, .name) else { return }
		var method = symbol(.method, tree.text(of: name), name: name, node: index)
		describe(&method, index, owner: type)
		method.arity = arity(of: index)
		type.members.append(method)
		guard method.name.lowercased() == "__construct", let list = child(index, .parameterList) else { return }
		let promoting: PHPModifiers = [.public, .protected, .private, .readonly, .final, .publicSet, .protectedSet, .privateSet]
		let parameters = tree.documentation(of: index)?.parameters
		for parameter in tree.children(of: list, .parameter) {
			let hooked = child(parameter, .propertyHook) != nil
			guard hooked || !tree.nodes[parameter].modifiers.isDisjoint(with: promoting),
			      let variable = child(parameter, .variable) else { continue }
			var promoted = property(variable, node: parameter)
			promoted.modifiers.remove(.byReference)
			let documented = tree.documentation(of: parameter)?.variable(promoted.name, unnamed: true)
				?? parameters?[promoted.name]
			promoted.type = resolved(tree.writtenType(of: parameter), documented, owner: type)
			type.members.append(promoted)
		}
	}

	private func arity(of index: Int) -> PHPArity? {
		guard let list = child(index, .parameterList) else { return nil }
		var result = PHPArity(required: 0, maximum: 0)
		for (at, parameter) in tree.children(of: list, .parameter).enumerated() {
			if tree.nodes[parameter].modifiers.contains(.variadic) {
				result.maximum = nil
				break
			}
			result.maximum = Int16(clamping: at + 1)
			let children = tree.children(of: parameter)
			let variable = children.firstIndex { tree.nodes[$0].kind == .variable } ?? 0
			let hasDefault = children.dropFirst(variable + 1).contains { tree.nodes[$0].kind != .propertyHook }
			// One that has a default before one without is required too.
			if !hasDefault { result.required = Int16(clamping: at + 1) }
		}
		if result.maximum != nil, readers.contains(where: { $0 >= tree.nodes[index].firstToken && $0 < tree.nodes[index].endToken }) { result.maximum = nil }
		return result
	}

	/// `@property` and `@method` of the class's doc comment.
	private func addDocumented(from index: Int, to type: inout PHPSymbol) {
		guard let comment = tree.docComment(before: Int(tree.nodes[index].firstToken)) else { return }
		let token = tree.tokens[comment]
		let documentation = PHPDocComment(tree.text(of: token))
		let members = documentation.properties.map { (PHPSymbol.Kind.property, $0) }
			+ documentation.methods.map { (PHPSymbol.Kind.method, $0) }
		guard !members.isEmpty else { return }
		var properties = Set(type.members.filter { $0.kind == .property }.map(\.name))
		var methods = Set(type.members.filter { $0.kind == .method }.map(\.name))
		let offsets = sourceOffsets(of: token)
		for (kind, member) in members {
			// A declaration in the code says more than its tag.
			let isNew = kind == .property ? properties.insert(member.name).inserted : methods.insert(member.name).inserted
			let end = member.offset + member.name.utf8.count
			guard isNew, offsets.map({ end < $0.count }) ?? true else { continue }
			let range = offsets.map { $0[member.offset]..<$0[end] }
				?? token.start + Int32(member.offset)..<token.start + Int32(end)
			var declared = PHPSymbol(kind: kind, name: member.name, modifiers: member.isStatic ? [.public, .static] : .public,
			                         nameRange: range, range: token.start..<token.end)
			declared.type = resolved(PHPType(), member.type, owner: type)
			type.members.append(declared)
		}
	}

	/// A doc comment is read as repaired UTF-8, where each invalid byte takes three. The
	/// source offset of every byte of that text, nil when the comment needs no repair.
	private func sourceOffsets(of token: PHPToken) -> [Int32]? {
		guard tree.text(of: token).utf8.count != Int(token.end - token.start) else { return nil }
		var bytes = tree.source[Int(token.start)..<Int(token.end)].makeIterator()
		var parser = Unicode.UTF8.ForwardParser()
		var offsets: [Int32] = []
		var at = token.start
		while true {
			switch parser.parseScalar(from: &bytes) {
			case .valid(let scalar):
				offsets += (0..<Int32(scalar.count)).map { at + $0 }
				at += Int32(scalar.count)
			case .error(let length):
				offsets += [at, at, at]
				at += Int32(length)
			case .emptyInput:
				return offsets + [at]
			}
		}
	}

	/// What a function or method returns, with its templates and the parameters that tell what they are.
	private func describe(_ symbol: inout PHPSymbol, _ index: Int, owner: PHPSymbol?) {
		let written = child(index, .returnType).map { tree.writtenType(of: $0) } ?? PHPType()
		let documentation = tree.documentation(of: index)
		let (names, templates) = PHPGenerics.names(in: documentation, suffix: "()", scope: scope, owner: owner, outer: typeNames)
		symbol.type = resolved(written, documentation?.returns, owner: owner, names: names)
		if symbol.type.hasRows { symbol.type = symbol.type.from(onlyRows(in: index)) }
		var parameters: [PHPGenerics.Parameter] = []
		defer { symbol.generics = PHPGenerics(templates: templates, parameters: parameters) }
		guard let documentation, !documentation.parameters.isEmpty, let list = child(index, .parameterList) else { return }
		for (position, parameter) in tree.children(of: list, .parameter).enumerated() {
			guard let name = child(parameter, .variable).map({ String(tree.text(of: $0).dropFirst()) }),
			      let type = documentation.parameters[name]?.resolved(in: scope, owner: owner, names: names),
			      type.hasTemplates || !type.callables.isEmpty else { continue }
			parameters.append(.init(name: name, position: position,
			                        isVariadic: tree.nodes[parameter].modifiers.contains(.variadic), type: type))
		}
	}

	/// The rows a method that returns some reads, nil when they may be from more places.
	private func onlyRows(in index: Int) -> PHPRowSource? {
		var found: PHPRowSource?
		var stack = [index]
		while let node = stack.popLast() {
			let children = tree.children(of: node)
			if tree.nodes[node].kind == .methodCall, children.count > 2, let argument = tree.children(of: children[2]).first {
				var rows: PHPRowSource?
				switch tree.text(of: children[1]).lowercased() {
				case "table":
					let text = tree.text(of: argument)
					guard tree.nodes[argument].kind == .literal, text.count > 2 else { return nil }
					rows = PHPRowSource(table: String(text.dropFirst().dropLast()))
				case "query", "fetch", "fetchall":
					rows = PHPEmbeddedSQL.read(argument, in: tree).flatMap { PHPRowSource(statement: $0.sql) }
				default: break
				}
				if let rows {
					guard found == nil || found == rows else { return nil }
					found = rows
				}
			}
			stack += children
		}
		return found
	}

	private func resolved(_ written: PHPType, _ documented: PHPType?, owner: PHPSymbol?, names: [String: PHPType]? = nil) -> PHPType {
		let native = written.resolved(in: scope, owner: owner)
		guard let documented else { return native }
		return native.refined(by: documented.resolved(in: scope, owner: owner, names: names ?? typeNames))
	}

	private func property(_ variable: Int, node: Int) -> PHPSymbol {
		var result = symbol(.property, String(tree.text(of: variable).dropFirst()), name: variable, node: node)
		result.modifiers = tree.nodes[node].modifiers
		return result
	}

	private func names(in index: Int?) -> [String] {
		guard let index else { return [] }
		return tree.children(of: index, .name).map { scope.resolveClass(tree.text(of: $0)) }
	}

	// MARK: Nodes

	private func symbol(_ kind: PHPSymbol.Kind, _ text: String, name: Int, node: Int) -> PHPSymbol {
		PHPSymbol(kind: kind, name: text, modifiers: tree.nodes[node].modifiers,
		          nameRange: bytes(name), range: bytes(node))
	}

	private func bytes(_ index: Int) -> Range<Int32> {
		let node = tree.nodes[index]
		let first = Int(node.firstToken), last = Int(node.endToken) - 1
		guard first <= last, tree.tokens.indices.contains(first), tree.tokens.indices.contains(last) else { return 0..<0 }
		return tree.tokens[first].start..<tree.tokens[last].end
	}

	private func child(_ index: Int, _ kind: PHPNodeKind) -> Int? {
		tree.child(index, kind)
	}
}
