import Foundation

/// The function or method called around a place of a PHP file or template, and which of its parameters is written there.
nonisolated enum PHPSignatureHelp {
	/// Declarations of one name shown at once.
	private static let maxShown = 5

	/// `source` returns the current text of a listed file.
	static func find(at offset: Int, in text: [UInt8], path: String, index: PHPIndex, database: PHPDatabase? = nil,
	                 given: [LatteVariable] = [], unsaved: @escaping (String) -> [UInt8]? = { _ in nil }, source: (String) -> [UInt8]?) -> SignatureHelp? {
		guard offset >= 0, offset <= text.count else { return nil }
		guard PHPReading.isLatte(path) else {
			return find(at: offset, in: text, path: path, index: index, database: database, bound: [:], given: [:], unsaved: unsaved, source: source)
		}
		guard let (code, place) = LatteCode.reading(template: text, index: index, at: offset, given: given) else { return nil }
		return find(at: place, in: code.source, path: path, index: index, database: database, bound: code.bound, given: code.given, unsaved: unsaved, source: source)
	}

	private static func find(at offset: Int, in text: [UInt8], path: String, index: PHPIndex, database: PHPDatabase?,
	                         bound: [String: [PHPIndex.Declaration]], given: [String: PHPType], unsaved: @escaping (String) -> [UInt8]?,
	                         source: (String) -> [UInt8]?) -> SignatureHelp? {
		var finder = PHPDefinition(index: index, path: path, unsaved: unsaved, tree: PHPParser.parse(text))
		guard let place = finder.callArguments(around: offset) else { return nil }
		finder.followsTraitUsers = true
		finder.database = database
		finder.bound = bound
		finder.given = given
		finder.parsed[path] = PHPSymbolCollector.symbols(in: finder.tree)
		var shown: [Description] = []
		for callable in finder.called(by: place.call) where shown.count < maxShown {
			let one: Description? = switch callable {
			case .closure(let node, let start): Description(ofClosure: node, start: start, in: finder.tree, call: place.call)
			case .declared(let declaration):
				source(declaration.path).flatMap {
					Description(of: declaration.symbol, in: $0, isBuiltIn: PHPIndex.isBuiltIn(declaration.path), type: finder.owner(of: declaration))
				}
			case .documented(let callback): Description(of: callback, name: finder.callee(of: place.call))
			case .property(let declaration):
				source(declaration.path).flatMap { PHPCallback(property: declaration.symbol, in: $0) }.map { Description(of: $0, name: finder.callee(of: place.call)) }
			}
			guard let one else { continue }
			if !shown.contains(where: { $0.signature.label == one.signature.label }) { shown.append(one) }
		}
		guard !shown.isEmpty else { return nil }
		// Of several the first that takes as many arguments.
		let active = shown.firstIndex { $0.parameter(for: place) != nil } ?? 0
		return SignatureHelp(signatures: shown.map(\.signature), activeSignature: active, activeParameter: shown[active].parameter(for: place))
	}

	/// The argument at a place.
	struct Place {
		/// The node of the call.
		let call: Int
		/// Arguments before this one.
		let position: Int
		/// `name:` before the value.
		let name: String?
		/// An argument before has a name, so the position says nothing.
		let isAfterNamed: Bool
	}

	/// A declaration in the words of the popup.
	private struct Description {
		let signature: SignatureHelp.Signature
		private let names: [String]
		private let isVariadic: Bool

		init?(of symbol: PHPSymbol, in source: [UInt8], isBuiltIn: Bool, type: PHPSymbol?) {
			guard let (tree, node) = Self.parsed(symbol, in: source) else { return nil }
			let comment = Self.docComment(before: Int(symbol.range.lowerBound), in: source)
			let isConstructor = symbol.name.lowercased() == "__construct"
			// The class without a name has no name to show.
			let name = isConstructor ? type.map { PHPDefinition.short($0.name) } ?? "class" : PHPDefinition.short(symbol.name)
			self.init(node, in: tree, name: name, comment: comment,
			          summary: isBuiltIn ? PHPManual.description(of: symbol, in: type) : comment.flatMap(Self.summary))
		}

		/// A closure called through what holds it.
		init(ofClosure node: Int, start: Int, in tree: PHPSyntaxTree, call: Int) {
			let callee = tree.children(of: call).first
			let comment = Self.docComment(before: Int(tree.tokens[start].start), in: tree.source)
			let name = callee.flatMap { tree.nodes[$0].kind == .variable ? tree.text(of: $0) : nil } ?? "function"
			self.init(node, in: tree, name: name, comment: comment, summary: comment.flatMap(Self.summary))
		}

		/// What a doc comment says about a callback.
		init(of callback: PHPCallback, name: String) {
			var label = name + "(", parameters: [SignatureHelp.Parameter] = []
			for (at, parameter) in callback.parameters.enumerated() {
				if at > 0 { label += ", " }
				let start = label.utf16.count
				label += parameter
				parameters.append(.init(range: start..<label.utf16.count, documentation: nil))
			}
			label += ")" + (callback.returns.map { ": " + $0 } ?? "")
			signature = .init(label: label, documentation: callback.summary.map { Markup(blocks: [.plain($0)]) }, parameters: parameters, activeParameter: nil)
			names = callback.parameters.map { parameter in
				parameter.lastIndex(of: "$").map { String(parameter[$0...].dropFirst().prefix { $0 == "_" || $0.isLetter || $0.isNumber }) } ?? ""
			}
			isVariadic = callback.parameters.last?.contains("...") == true
		}

		private init(_ node: Int, in tree: PHPSyntaxTree, name: String, comment: String?, summary: String?) {
			let list = tree.child(node, .parameterList).map { tree.children(of: $0, .parameter) } ?? []
			var label = name + "("
			var parameters: [SignatureHelp.Parameter] = [], names: [String] = []
			for (at, parameter) in list.enumerated() {
				if at > 0 { label += ", " }
				let name = tree.child(parameter, .variable).map { tree.text(of: $0) } ?? ""
				let start = label.utf16.count
				label += Self.text(of: parameter, in: tree)
				let written = tree.children(of: parameter).first { Self.types.contains(tree.nodes[$0].kind) }.map { tree.text(of: $0) }
				let tag = comment.flatMap { Self.tag(of: name, in: $0, declared: written) }
				parameters.append(.init(range: start..<label.utf16.count, documentation: tag.map { Markup(blocks: [.plain($0)]) }))
				names.append(String(name.dropFirst()))
			}
			label += ")"
			if let returned = tree.child(node, .returnType) {
				let type = tree.text(of: returned).drop { $0 == ":" || $0.isWhitespace }
				if !type.isEmpty { label += ": " + type }
			}
			signature = .init(label: label, documentation: summary.map { Markup(blocks: [.plain($0)]) }, parameters: parameters, activeParameter: nil)
			self.names = names
			isVariadic = list.last.map { tree.nodes[$0].modifiers.contains(.variadic) } ?? false
		}

		/// Nil when no parameter takes the argument.
		func parameter(for place: Place) -> Int? {
			if let name = place.name { return names.firstIndex(of: name) ?? (isVariadic ? names.count - 1 : nil) }
			if place.isAfterNamed { return nil }
			return place.position < names.count ? place.position : isVariadic ? names.count - 1 : nil
		}

		private static let types: Set<PHPNodeKind> = [.namedType, .nullableType, .unionType, .intersectionType]

		/// Only the declaration is parsed, the file of what PHP brings is large.
		private static func parsed(_ symbol: PHPSymbol, in source: [UInt8]) -> (PHPSyntaxTree, Int)? {
			let start = Int(symbol.range.lowerBound), end = Int(symbol.range.upperBound), name = Int(symbol.nameRange.lowerBound)
			guard start >= 0, start <= name, name < end, end <= source.count else { return nil }
			if symbol.kind == .function {
				let tree = PHPParser.parse(Array("<?php ".utf8) + source[start..<end])
				return tree.child(0, .function).map { (tree, $0) }
			}
			let tree = PHPParser.parse(Array("<?php class A {".utf8) + source[start..<end] + Array("}".utf8))
			if let body = tree.child(0, .classDeclaration).flatMap({ tree.child($0, .classBody) }), let method = tree.child(body, .method) { return (tree, method) }
			// `@method int find(string $name)` of a doc comment.
			let line = source[name...].prefix { $0 != 0x0A }
			guard let close = line.lastIndex(of: UInt8(ascii: ")")) else { return nil }
			let documented = PHPParser.parse(Array("<?php function ".utf8) + line[...close] + Array(" {}".utf8))
			return documented.child(0, .function).map { (documented, $0) }
		}

		/// The parameter on one line, without its attributes, visibility and hooks.
		private static func text(of parameter: Int, in tree: PHPSyntaxTree) -> String {
			let node = tree.nodes[parameter]
			let end = tree.child(parameter, .propertyHook).map { Int(tree.nodes[$0].firstToken) } ?? Int(node.endToken)
			var result = ""
			var first = Int(node.firstToken)
			while first < end, let after = skipped(at: first, in: tree) { first = after }
			for token in tree.tokens[min(first, end)..<end] {
				let text = tree.text(of: token)
				if token.kind == .comment || token.kind == .docComment { continue }
				if token.kind != .whitespace { result += text } else if result.last != " " { result += " " }
			}
			if result.hasSuffix("{") { result.removeLast() }
			return result.trimmingCharacters(in: .whitespaces)
		}

		/// The token after a visibility like `private(set)`, an attribute or space at the start of a parameter.
		private static func skipped(at token: Int, in tree: PHPSyntaxTree) -> Int? {
			func text(_ at: Int) -> String { at < tree.tokens.count ? tree.text(of: tree.tokens[at]).lowercased() : "" }
			if tree.tokens[token].isTrivia { return token + 1 }
			if tree.tokens[token].kind == .attrOpen {
				var depth = 0, at = token
				while at < tree.tokens.count {
					if tree.tokens[at].kind == .attrOpen || text(at) == "[" { depth += 1 } else if text(at) == "]" { depth -= 1 }
					at += 1
					if depth == 0 { return at }
				}
				return at
			}
			guard modifiers.contains(text(token)) else { return nil }
			return text(token + 1) == "(" && text(token + 2) == "set" ? token + 4 : token + 1
		}

		private static let modifiers: Set<String> = ["public", "protected", "private", "readonly", "final"]

		private static func docComment(before start: Int, in source: [UInt8]) -> String? {
			var end = start
			while end > 0, source[end - 1].isASCIISpace { end -= 1 }
			guard end > 4, source[end - 1] == UInt8(ascii: "/"), source[end - 2] == UInt8(ascii: "*") else { return nil }
			var at = end - 3
			while at > 0, !(source[at] == UInt8(ascii: "*") && source[at - 1] == UInt8(ascii: "/")) { at -= 1 }
			guard at > 0, source[at + 1] == UInt8(ascii: "*") else { return nil }
			return PHPHover.clean(String(decoding: source[(at - 1)..<end], as: UTF8.self))
		}

		/// The first paragraph before the tags.
		private static func summary(_ comment: String) -> String? {
			let lines = comment.split(separator: "\n", omittingEmptySubsequences: false).prefix { !$0.isEmpty && !$0.hasPrefix("@") }
			let text = lines.joined(separator: "\n")
			return text.isEmpty || text.lowercased().hasPrefix("{@inheritdoc") ? nil : text
		}

		/// The `@param` of the variable, nil when it says no more than the code.
		private static func tag(of variable: String, in comment: String, declared: String?) -> String? {
			var found: [Substring] = []
			for line in comment.split(separator: "\n", omittingEmptySubsequences: false) {
				if line.hasPrefix("@") || line.isEmpty {
					if !found.isEmpty { break }
					let names = line.split { !($0 == "$" || $0 == "_" || $0.isLetter || $0.isNumber) }
					if line.hasPrefix("@param "), names.first(where: { $0.hasPrefix("$") }) == variable[...] { found = [line] }
				} else if !found.isEmpty {
					found.append(line)
				}
			}
			let text = found.joined(separator: "\n")
			let words = text.split(whereSeparator: \.isWhitespace).dropFirst().map(String.init)
			let isKnown = words.last == variable && words.dropLast().joined() == (declared ?? "")
			return text.isEmpty || isKnown ? nil : text
		}
	}
}

nonisolated private extension PHPDefinition {
	/// The call whose arguments surround the place, found by the brackets before it, as the closing one is often not written yet.
	func callArguments(around offset: Int) -> PHPSignatureHelp.Place? {
		var at = (tree.tokens.firstIndex { Int($0.end) > offset || $0.kind == .eof } ?? tree.tokens.count) - 1
		var depth = 0, position = 0, isAfterNamed = false, name: String?, isFirst = true
		while at >= 0 {
			let token = tree.tokens[at]
			switch (token.kind, tree.source[Int(token.start)]) {
			case (.openTag, _), (.closeTag, _), (.inlineHTML, _): return nil
			case (.attrOpen, _):
				if depth > 0 { depth -= 1 } else { (position, isAfterNamed, name, isFirst) = (0, false, nil, true) }
			case (.op, UInt8(ascii: ")")), (.op, UInt8(ascii: "]")), (.op, UInt8(ascii: "}")): depth += 1
			case (.op, UInt8(ascii: "(")) where depth == 0:
				if let call = call(openedBy: at) { return .init(call: call, position: position, name: name, isAfterNamed: isAfterNamed) }
				(position, isAfterNamed, name, isFirst) = (0, false, nil, true)
			case (.op, UInt8(ascii: "[")) where depth == 0: (position, isAfterNamed, name, isFirst) = (0, false, nil, true)
			case (.op, UInt8(ascii: "(")), (.op, UInt8(ascii: "[")): depth -= 1
			case (.op, UInt8(ascii: "{")):
				// Inside of a function given as an argument.
				guard depth > 0 else { return nil }
				depth -= 1
			case (.op, UInt8(ascii: ";")) where depth == 0: return nil
			case (.op, UInt8(ascii: ",")) where depth == 0:
				position += 1
				isFirst = false
			case (.ident, _) where depth == 0:
				if isLabel(at) { if isFirst { name = tree.text(of: token) } else { isAfterNamed = true } }
			default: break
			}
			at -= 1
		}
		return nil
	}

	/// `name:` of a named argument.
	private func isLabel(_ token: Int) -> Bool {
		func next(_ start: Int, _ step: Int) -> PHPToken? {
			var at = start + step
			while tree.tokens.indices.contains(at), tree.tokens[at].isTrivia { at += step }
			return tree.tokens.indices.contains(at) ? tree.tokens[at] : nil
		}
		guard let after = next(token, 1), let before = next(token, -1), tree.text(of: after) == ":" else { return false }
		return ["(", ","].contains(tree.text(of: before))
	}

	/// What is called through a value, without the brackets around.
	func callee(of call: Int) -> String {
		var node = tree.children(of: call).first
		while let inner = node, tree.nodes[inner].kind == .parenthesized { node = tree.children(of: inner).first }
		guard let node, [.variable, .propertyFetch, .staticPropertyFetch].contains(tree.nodes[node].kind) else { return "function" }
		return tree.text(of: node).filter { !$0.isWhitespace }
	}

	private func call(openedBy token: Int) -> Int? {
		var finder = self
		finder.locate(token)
		guard let list = finder.chain.lastIndex(where: { tree.nodes[$0].kind == .argumentList && tree.nodes[$0].firstToken == Int32(token) }), list > 0 else { return nil }
		return finder.chain[list - 1]
	}

	/// The type that declares a member.
	func owner(of member: PHPIndex.Declaration) -> PHPSymbol? {
		guard member.symbol.kind == .method else { return nil }
		return (parsed[member.path] ?? index.symbols(in: member.path)).first { $0.kind != .function && $0.range.contains(member.symbol.range.lowerBound) }
	}
}

nonisolated extension PHPDefinition {
	/// The declarations of what the call calls.
	mutating func called(by call: Int) -> [Callable] {
		let children = tree.children(of: call), kind = tree.nodes[call].kind, first = Int(tree.nodes[call].firstToken)
		if kind == .call, let callee = children.first, tree.nodes[callee].kind != .name {
			readScope(before: first)
			locate(first)
			return callables(in: callee, before: first)
		}
		if kind == .anonymousClass {
			readScope(before: first)
			let own = PHPSymbolCollector.anonymousClass(at: call, of: tree, scope: scope)
			return search("__construct", [.method], in: [(path, own)]).map(Callable.declared)
		}
		let isMember = kind == .methodCall || kind == .staticCall
		guard let name = isMember ? children.dropFirst().first : children.first, tree.nodes[name].kind == .name else { return [] }
		let token = Int(tree.nodes[name].firstToken)
		readScope(before: token)
		let found = resolve(token: token)
		guard kind == .newExpression || kind == .attribute else { return found.filter { $0.symbol.kind == .function || $0.symbol.kind == .method }.map(Callable.declared) }
		return search("__construct", [.method], in: found.map { ($0.path, $0.symbol) }).map(Callable.declared)
	}
}
