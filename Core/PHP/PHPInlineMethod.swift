/// Puts the body of a function or method where it is called, and removes the declaration once nothing
/// is left that may use it. A body that only returns a value goes into the expression with the call.
/// Any other body goes before the statement with the call, so the call has to run first in it.
/// Calls where this could change what the code does stay as they are.
nonisolated public struct PHPInlineMethod: Sendable {
	public enum Refusal: Error, Equatable {
		/// No function or method here. Constructors and magic methods are none that can move.
		case unknown
		case outsideProject
		/// Generators, static variables, references, access to variables by name, nested declarations.
		case unsupportedBody
		/// It returns before its end.
		case returns
		case recursive
		/// Another type overrides the method or declares it.
		case overridden
		case noCalls
		/// Unpacked, missing, unknown or surplus arguments.
		case arguments
		/// The code would run at another time, or there is no place for its statements.
		case place
		/// Members or names of the class that the place of the call does not reach.
		case hidden
	}

	public struct Plan: Sendable {
		/// By file, in file order.
		public internal(set) var edits: [String: [PHPChangeSignature.Edit]] = [:]
		/// What the edits replace, lowercase (to check the files did not change).
		public internal(set) var replaced: Set<String> = []
		public internal(set) var inlined = 0
		/// Places that use the declaration, or may use it, after the change.
		public internal(set) var left = 0
		public internal(set) var removesDeclaration = false
		public internal(set) var losesComments = false
	}

	public let name: String
	/// The caret was on a call, which can also be the only one to change.
	public let isCall: Bool
	/// PHP or a framework may call it by its name.
	public let isImplicit: Bool
	/// Replacing all calls, and only the one at the caret.
	private let all: Result<Plan, Refusal>
	private let one: Result<Plan, Refusal>

	/// The files that change.
	public var paths: Set<String> { Set([all, one].compactMap { try? $0.get() }.flatMap(\.edits.keys)) }

	public func plan(onlyThis: Bool) throws -> Plan { try (onlyThis ? one : all).get() }

	/// `files` are the project's own. `read` gives a file's current text.
	public static func prepare(at offset: Int, source: [UInt8], path: String, index: PHPIndex,
	                           files: [String], read: @escaping (String) -> [UInt8]?) throws -> PHPInlineMethod {
		let text = { (file: String) in file == path ? source : read(file) }
		var finder = PHPDefinition(index: index, path: path, unsaved: text, tree: PHPParser.parse(source))
		finder.parsed[path] = PHPSymbolCollector.symbols(in: finder.tree)
		let found = finder.find(at: offset)
		guard found.count == 1, let declared = found.first, [.function, .method].contains(declared.symbol.kind) else { throw Refusal.unknown }
		let name = PHPDefinition.short(declared.symbol.name)
		guard declared.symbol.kind == .function || !name.hasPrefix("__") else { throw Refusal.unknown }
		guard files.contains(declared.path), let home = text(declared.path) else { throw Refusal.outsideProject }

		let start = declared.symbol.nameRange.lowerBound
		let callee = try Callee(declared: start, in: PHPCode(path: declared.path, source: home, index: index, read: text), read: text)
		let search: PHPSafeDelete
		do {
			search = try PHPSafeDelete.prepare(at: Int(start), source: home, path: declared.path, index: index, files: files, read: text)
		} catch { throw Refusal.unknown }
		if search.isInherited { throw Refusal.overridden }

		let asked = search.usages.first { $0.path == path && Int($0.range.lowerBound) <= offset && offset <= Int($0.range.upperBound) }
		func result(_ usages: [PHPUsages.Usage], others: Int, removing: Range<Int>?) -> Result<Plan, Refusal> {
			do {
				return .success(try plan(callee, usages, others: others, removing: removing) { file in
					file == declared.path ? callee.code : text(file).map { PHPCode(path: file, source: $0, index: index, read: text) }
				})
			} catch { return .failure(error as? Refusal ?? .place) }
		}
		// An unknown parent or interface may ask for the method.
		let isImplicit = search.isImplicit || !declared.symbol.modifiers.contains(.private) && callee.owner.map { hasUnknownParent($0, index) } == true
		let keeps = isImplicit || callee.mayRepeat
		return PHPInlineMethod(
			name: name, isCall: asked != nil, isImplicit: isImplicit,
			all: result(search.usages, others: search.possible.count, removing: keeps ? nil : search.range),
			one: result(asked.map { [$0] } ?? [], others: 0, removing: nil))
	}

	private static func hasUnknownParent(_ type: PHPSymbol, _ index: PHPIndex) -> Bool {
		var next = type.extends + type.implements + type.traits
		var seen: Set<String> = []
		while let name = next.popLast(), seen.count <= PHPDefinition.maxTypes {
			guard seen.insert(name.lowercased()).inserted else { continue }
			let found = index.declarations(of: name, in: .type)
			if found.isEmpty { return true }
			next += found.flatMap { $0.symbol.extends + $0.symbol.implements + $0.symbol.traits }
		}
		return false
	}

	private static func plan(_ callee: Callee, _ usages: [PHPUsages.Usage], others: Int, removing: Range<Int>?,
	                         code: (String) -> PHPCode?) throws -> Plan {
		guard !usages.isEmpty else { throw Refusal.noCalls }
		var plan = Plan()
		var problem: Refusal?
		for (file, places) in Dictionary(grouping: usages, by: \.path).sorted(by: { $0.key < $1.key }) {
			// Templates and configuration only have calls that stay.
			guard PHPReading(file, [], index: callee.code.index).isPHP, let code = code(file) else {
				plan.left += places.count
				continue
			}
			var caller = Caller(code)
			let calls = places.compactMap { caller.call(at: Int($0.range.lowerBound)) }.sorted { caller.length($0) < caller.length($1) }
			plan.left += places.count - calls.count
			if calls.count < places.count { problem = problem ?? .place }
			for call in calls {
				do {
					try caller.inline(callee, at: call)
					plan.inlined += 1
				} catch {
					problem = problem ?? error as? Refusal
					plan.left += 1
				}
			}
			plan.losesComments = plan.losesComments || caller.losesComments
			try plan.add(caller.edits, to: code)
		}
		guard plan.inlined > 0 else { throw problem ?? .noCalls }
		plan.left += others
		if plan.left == 0, let removing {
			plan.removesDeclaration = true
			try plan.add([(removing, "")], to: callee.code)
		}
		return plan
	}
}

nonisolated private extension PHPInlineMethod.Plan {
	/// Adds edits of a file, which has to stay valid with them.
	mutating func add(_ new: [(range: Range<Int>, text: String)], to code: PHPCode) throws {
		guard !new.isEmpty else { return }
		var list = edits[code.path] ?? []
		for edit in new {
			replaced.insert(String(decoding: code.tree.source[edit.range], as: UTF8.self).lowercased())
			list.append(.init(range: Int32(edit.range.lowerBound)..<Int32(edit.range.upperBound), text: edit.text))
		}
		list.sort { $0.range.lowerBound < $1.range.lowerBound }
		edits[code.path] = list
		var bytes = code.tree.source
		for edit in list.reversed() { bytes.replaceSubrange(Int(edit.range.lowerBound)..<Int(edit.range.upperBound), with: Array(edit.text.utf8)) }
		if code.tree.diagnostics.isEmpty, !PHPParser.parse(bytes).diagnostics.isEmpty { throw PHPInlineMethod.Refusal.place }
	}
}

/// A parsed file and what its names mean.
nonisolated private struct PHPCode {
	let path: String
	let index: PHPIndex
	let tree: PHPSyntaxTree
	let walk: PHPExtractVariable.Walk
	let finder: PHPDefinition

	static let functions: Set<PHPNodeKind> = [.closure, .arrowFunction]
	private static let types: Set<PHPNodeKind> = [.classDeclaration, .interfaceDeclaration, .traitDeclaration, .enumDeclaration, .anonymousClass]

	init(path: String, source: [UInt8], index: PHPIndex, read: @escaping (String) -> [UInt8]?) {
		(self.path, self.index) = (path, index)
		tree = PHPParser.parse(source)
		walk = .init(tree)
		var finder = PHPDefinition(index: index, path: path, unsaved: read, tree: tree)
		finder.parsed[path] = PHPSymbolCollector.symbols(in: tree)
		self.finder = finder
	}

	func finder(at node: Int) -> PHPDefinition {
		var result = finder
		result.readScope(before: Int(tree.nodes[node].firstToken))
		return result
	}

	/// The class around a node.
	func type(around node: Int) -> Int? {
		var at = walk.parents[node]
		while at >= 0, !Self.types.contains(tree.nodes[at].kind) { at = walk.parents[at] }
		return at < 0 ? nil : at
	}

	func text(_ node: Int) -> String { String(decoding: tree.source[walk.span(node)], as: UTF8.self) }

	func isFirst(_ node: Int) -> Bool { tree.children(of: walk.parents[node]).first == node }

	func nodes(in range: Range<Int>) -> [Int] {
		tree.nodes.indices.filter { !walk.span($0).isEmpty && range.lowerBound <= walk.span($0).lowerBound && walk.span($0).upperBound <= range.upperBound }
	}

	/// The spaces at the start of the line.
	func indent(at offset: Int) -> String {
		let start = tree.source[..<offset].lastIndex(of: 10).map { $0 + 1 } ?? 0
		return String(decoding: tree.source[start...].prefix { $0 == 32 || $0 == 9 }, as: UTF8.self)
	}

	/// Whether nothing that does or reads more than a variable runs in `statement` before `node`.
	/// A value that only reads may come after other reads.
	func runsFirst(_ node: Int, in statement: Int, onlyReads: Bool = false) -> Bool {
		let start = walk.span(node).lowerBound, whole = walk.span(statement)
		if tree.nodes[statement].kind == .echo, let first = tree.children(of: statement).first, walk.span(first).upperBound <= start { return false }
		// The place an assignment around it writes to is reached after the value is known.
		var targets: [Range<Int>] = []
		var at = node
		while at != statement, walk.parents[at] >= 0 {
			let parent = walk.parents[at], parts = tree.children(of: parent)
			if tree.nodes[parent].kind == .assignment, parts.count == 2, parts[1] == at, !tree.isImpure(parts[0]) { targets.append(walk.span(parts[0])) }
			at = parent
		}
		let reads: Set<PHPNodeKind> = onlyReads ? [.propertyFetch, .staticPropertyFetch, .classConstFetch, .arrayAccess] : []
		let plain = reads.union([.name, .variable, .literal])
		return nodes(in: whole.lowerBound..<start).allSatisfy { before in
			plain.contains(tree.nodes[before].kind) || targets.contains { $0.contains(walk.span(before).lowerBound) }
		}
	}

	/// The text of `range` with some places replaced. Its lines move from one indentation to another,
	/// except for those that are part of a string.
	func render(_ range: Range<Int>, _ edits: [(range: Range<Int>, text: String)], from old: String, to new: String) -> String {
		var starts: Set<Int> = []
		for token in tree.tokens where token.isTrivia && Int(token.end) > range.lowerBound && Int(token.start) < range.upperBound {
			for at in Int(token.start)..<Int(token.end) where tree.source[at] == 10 { starts.insert(at + 1) }
		}
		let old = Array(old.utf8), new = Array(new.utf8)
		var result: [UInt8] = []
		var next = edits.filter { range.lowerBound <= $0.range.lowerBound && $0.range.upperBound <= range.upperBound }
			.sorted { $0.range.lowerBound < $1.range.lowerBound }[...]
		var at = range.lowerBound
		while at < range.upperBound {
			if starts.contains(at), at > range.lowerBound {
				let line = tree.source[at..<range.upperBound]
				if line.starts(with: old) { at += old.count }
				if let first = tree.source[at..<range.upperBound].first(where: { $0 != 32 && $0 != 9 && $0 != 13 }), first != 10 { result += new }
				starts.remove(at)
				guard at < range.upperBound else { break }
			}
			if let edit = next.first, edit.range.lowerBound == at {
				result += Array(edit.text.utf8)
				at = edit.range.upperBound
				next = next.dropFirst()
			} else {
				result.append(tree.source[at])
				at += 1
			}
		}
		return String(decoding: result.filter { $0 != 13 }, as: UTF8.self)
	}
}

/// The function whose body moves.
nonisolated private struct Callee {
	typealias Refusal = PHPInlineMethod.Refusal

	/// `$this` is a parameter too, the first one.
	struct Parameter {
		let name: String
		/// The default value.
		let value: Int?
		/// Where the body reads it, outside of closures.
		var places: [Int] = []
		/// The body changes it or takes a reference.
		var isChanged = false
		/// Only a variable can stand at one of the places.
		var needsVariable = false
		/// A closure uses it by its name.
		var isPinned = false
	}

	let code: PHPCode
	let node: Int
	/// The class it belongs to, nil for a function.
	let type: Int?
	let owner: PHPSymbol?
	let isStatic: Bool
	var parameters: [Parameter] = []
	/// Its own variables outside of closures.
	private(set) var locals: [String: [Int]] = [:]
	/// Variables that closures use, whose names cannot change.
	private(set) var pinned: Set<String> = []
	/// From the first comment or statement to the last one before the final `return`.
	private(set) var statements: Range<Int>?
	private(set) var first: Int?
	private(set) var result: Int?
	/// Comments that no statement takes along.
	private(set) var hasLooseComments = false
	/// A call in the body may be one of the function itself.
	private(set) var mayRepeat = false
	/// `self`, `static` or `parent` is written in it.
	private(set) var namesClass = false
	private(set) var namesStatic = false
	/// Members it uses, those of `$this` apart. nil when one is named at run time.
	private(set) var members: (all: Set<String>, own: Set<String>)? = ([], [])
	private(set) var namesFile = false

	private static let superglobals: Set<String> = [
		"$GLOBALS", "$_GET", "$_POST", "$_COOKIE", "$_FILES", "$_SERVER", "$_ENV", "$_REQUEST", "$_SESSION",
	]
	private static let forbidden: Set<PHPNodeKind> = [
		.yieldExpression, .global, .staticVariables, .goto, .label, .function, .classDeclaration, .interfaceDeclaration, .traitDeclaration,
		.enumDeclaration, .anonymousClass, .inlineHTML, .haltCompiler, .declare, .dynamicVariable, .error, .constDeclaration, .namespace,
		.useDeclaration,
	]
	private static let forbiddenWords: Set<String> = [
		"func_get_args", "func_get_arg", "func_num_args", "debug_backtrace", "__function__", "__method__", "__line__",
	]
	static let accesses: Set<PHPNodeKind> = [.propertyFetch, .methodCall, .staticCall, .classConstFetch, .staticPropertyFetch]

	init(declared start: Int32, in code: PHPCode, read: @escaping (String) -> [UInt8]?) throws {
		let tree = code.tree, walk = code.walk
		guard let node = tree.nodes.indices.first(where: { node in
			[.function, .method].contains(tree.nodes[node].kind)
				&& tree.child(node, .name).map { walk.span($0).lowerBound == Int(start) } == true
		}) else { throw Refusal.unknown }
		(self.code, self.node) = (code, node)
		type = tree.nodes[node].kind == .method ? code.type(around: node) : nil
		var finder = code.finder(at: node)
		finder.locate(Int(tree.nodes[node].firstToken))
		owner = type == nil ? nil : finder.enclosingType()
		isStatic = tree.nodes[node].modifiers.contains(.static)
		guard let block = tree.child(node, .block), !tree.nodes[node].modifiers.contains(.byReference) else { throw Refusal.unsupportedBody }
		let whole = walk.span(node)
		if tree.diagnostics.contains(where: { Int($0.start) <= whole.upperBound && Int($0.end) >= whole.lowerBound }) { throw Refusal.unsupportedBody }

		if type != nil, !isStatic { parameters.append(Parameter(name: "$this", value: nil)) }
		for parameter in tree.child(node, .parameterList).map({ tree.children(of: $0, .parameter) }) ?? [] {
			guard tree.nodes[parameter].modifiers.isDisjoint(with: [.byReference, .variadic]), let variable = tree.child(parameter, .variable) else {
				throw Refusal.unsupportedBody
			}
			let value = tree.children(of: parameter).drop { $0 != variable }.dropFirst().first
			parameters.append(Parameter(name: tree.text(of: variable), value: value))
		}
		try readStatements(of: block)
		try readNames(of: block)
		try readVariables(of: block, PHPInlining(tree: tree, walk: walk, finder: finder, owner: node, read: read))
	}

	private mutating func readStatements(of block: Int) throws {
		let tree = code.tree, walk = code.walk
		var list = tree.children(of: block)
		let inner = (walk.span(block).lowerBound + 1)..<(walk.span(block).upperBound - 1)
		var end = inner.upperBound
		if let last = list.last, tree.nodes[last].kind == .returnStatement {
			result = tree.children(of: last).first
			end = walk.span(last).lowerBound
			list.removeLast()
		}
		// Any other `return`, not counting those of closures.
		var stack = list
		while let next = stack.popLast() {
			if tree.nodes[next].kind == .returnStatement { throw Refusal.returns }
			if !PHPCode.functions.contains(tree.nodes[next].kind) { stack += tree.children(of: next) }
		}
		first = list.first
		let kept = result.map(walk.span)
		let comments = tree.tokens.filter {
			($0.kind == .comment || $0.kind == .docComment) && Int($0.start) >= inner.lowerBound && Int($0.end) <= inner.upperBound
				&& kept?.contains(Int($0.start)) != true
		}
		guard !list.isEmpty else {
			hasLooseComments = !comments.isEmpty
			return
		}
		hasLooseComments = comments.contains { Int($0.start) >= end }
		let isSpace = { (byte: UInt8) in [9, 10, 13, 32].contains(byte) }
		let region = tree.source[inner.lowerBound..<end]
		guard let from = region.firstIndex(where: { !isSpace($0) }), let to = region.lastIndex(where: { !isSpace($0) }) else { return }
		statements = from..<(to + 1)
	}

	/// What the body names besides variables.
	private mutating func readNames(of block: Int) throws {
		let tree = code.tree, walk = code.walk
		let body = tree.nodes[node]
		for token in tree.tokens[Int(body.firstToken)..<Int(body.endToken)] where token.kind == .ident || token.kind == .name {
			let word = PHPNameScope.plain(tree.text(of: token)).lowercased()
			if Self.forbiddenWords.contains(word) { throw Refusal.unsupportedBody }
			if ["__file__", "__dir__", "__namespace__"].contains(word) { namesFile = true }
		}
		let short = tree.child(node, .name).map { tree.text(of: $0).lowercased() } ?? ""
		let own = walk.span(tree.child(node, .name) ?? node).lowerBound
		let values = parameters.compactMap(\.value).flatMap { code.nodes(in: walk.span($0)) }
		for at in code.nodes(in: walk.span(block)) + values {
			let kind = tree.nodes[at].kind, parent = walk.parents[at]
			if Self.forbidden.contains(kind) { throw Refusal.unsupportedBody }
			if kind == .name || kind == .namedType {
				let word = tree.text(of: at).lowercased()
				if ["self", "static", "parent", "__class__", "__trait__"].contains(word) { namesClass = true }
				if word == "static" { namesStatic = true }
				if word == short, [.call, .methodCall, .staticCall].contains(tree.nodes[parent].kind) {
					let token = Int(tree.nodes[at].endToken) - 1
					var finder = code.finder(at: at)
					let found = finder.resolve(token: token)
					if found.contains(where: { $0.path == code.path && Int($0.symbol.nameRange.lowerBound) == own }) { throw Refusal.recursive }
					if found.isEmpty { mayRepeat = true }
				}
			}
			if Self.accesses.contains(kind) {
				let parts = tree.children(of: at)
				let isNamed = parts.count > 1 && (tree.nodes[parts[1]].kind == .name || kind == .staticPropertyFetch && tree.nodes[parts[1]].kind == .variable)
				guard isNamed else { members = nil; continue }
				let name = tree.text(of: parts[1]).drop { $0 == "$" }.lowercased()
				members?.all.insert(name)
				if tree.text(of: parts[0]) == "$this" { members?.own.insert(name) }
			}
		}
	}

	private mutating func readVariables(of block: Int, _ uses: PHPInlining) throws {
		let tree = code.tree, walk = code.walk
		var uses = uses
		var places: [String: [Int]] = [:]
		var changed: Set<String> = []
		var stack = [block]
		while let at = stack.popLast() {
			switch tree.nodes[at].kind {
			case .closure, .arrowFunction:
				let isClosure = tree.nodes[at].kind == .closure
				var names = isClosure ? Set(tree.children(of: at, .closureUse).flatMap { use in tree.children(of: use) }.flatMap { walk.variables(in: $0) })
					: walk.variables(in: at)
				if isClosure {
					if tree.children(of: at, .closureUse).contains(where: { tree.text(of: $0).contains("&") }) { changed.formUnion(names.map { "$" + $0 }) }
				} else {
					for inner in code.nodes(in: walk.span(at)) where tree.nodes[inner].kind == .parameter {
						names.subtract(tree.child(inner, .variable).map { [String(tree.text(of: $0).dropFirst())] } ?? [])
					}
				}
				if walk.variables(in: at).contains("this") { names.insert("this") }
				pinned.formUnion(names.map { "$" + $0 })
				continue
			case .variable:
				let name = tree.text(of: at)
				// `Foo::$bar` is a member.
				if tree.nodes[walk.parents[at]].kind == .staticPropertyFetch, !code.isFirst(at) { break }
				if !Self.superglobals.contains(name) { places[name, default: []].append(at) }
			default: break
			}
			stack += tree.children(of: at).reversed()
		}
		do {
			for (name, list) in places { try uses.refuseNames(name, besides: list + closureVariables(named: name)) }
			// Also without a variable, for `include` and `goto`.
			if places.isEmpty { try uses.refuseNames("$this", besides: closureVariables(named: "$this")) }
		} catch { throw Refusal.unsupportedBody }
		for at in parameters.indices {
			let name = parameters[at].name, list = places.removeValue(forKey: name) ?? []
			parameters[at].places = list.sorted { walk.span($0).lowerBound < walk.span($1).lowerBound }
			parameters[at].isPinned = pinned.contains(name)
			parameters[at].isChanged = try changed.contains(name) || list.contains { place in
				// A property belongs to the object, the variable stays the same.
				if tree.nodes[walk.parents[place]].kind == .propertyFetch, code.isFirst(place) { return false }
				return try uses.use(of: place) != .read || uses.takesReference(place)
			}
			parameters[at].needsVariable = list.contains(where: needsVariable)
		}
		if places["$this"] != nil { throw Refusal.unsupportedBody }
		locals = places
	}

	private func closureVariables(named name: String) -> [Int] {
		code.nodes(in: code.walk.span(node)).filter { code.tree.nodes[$0].kind == .variable && code.tree.text(of: $0) == name }
	}

	private func needsVariable(_ place: Int) -> Bool {
		let tree = code.tree, parent = code.walk.parents[place], kind = tree.nodes[parent].kind
		if kind == .newExpression || Self.accesses.contains(kind) && !code.isFirst(place) { return true }
		// `$name::create()` takes the class from a string.
		if [.staticCall, .classConstFetch, .staticPropertyFetch, .call].contains(kind), code.isFirst(place) { return true }
		var at = place
		while at != node {
			at = code.walk.parents[at]
			if tree.nodes[at].kind == .interpolatedString { return true }
			if tree.nodes[at].kind == .call, let name = tree.children(of: at).first, tree.text(of: name).lowercased() == "isset" { return true }
		}
		let before = code.tree.tokens[..<Int(tree.nodes[place].firstToken)].last { !$0.isTrivia }
		return before.map { tree.text(of: $0).lowercased() } == "instanceof"
	}
}

/// A file with calls, which are replaced one after another.
nonisolated private struct Caller {
	typealias Refusal = PHPInlineMethod.Refusal

	struct Call {
		let node: Int
		let name: Int
		let list: Int
		/// What stands before `->` or `::`.
		let receiver: Int?
	}

	/// The value of a parameter.
	private struct Argument {
		let text: String
		let kind: PHPNodeKind
		/// Reading it later or more often gives the same.
		let isStable: Bool
		let isVariable: Bool
		let isImpure: Bool
		/// It assigns, so variables read around it matter.
		let assigns: Bool
	}

	private let code: PHPCode
	private var tree: PHPSyntaxTree { code.tree }
	private var walk: PHPExtractVariable.Walk { code.walk }
	/// Statements that go before the one at an offset.
	private var insertions: [Int: String] = [:]
	private var replacements: [(range: Range<Int>, text: String, kind: PHPNodeKind)] = []
	/// Names that inlined statements brought into a function.
	private var added: [Int: Set<String>] = [:]
	private(set) var losesComments = false

	init(_ code: PHPCode) { self.code = code }

	/// In no order, an insertion joined with the replacement that starts there.
	var edits: [(range: Range<Int>, text: String)] {
		var rest = insertions
		let changes = replacements.map { ($0.range, (rest.removeValue(forKey: $0.range.lowerBound) ?? "") + $0.text) }
		return (changes + rest.map { ($0.key..<$0.key, $0.value) }).map { edit in
			(edit.0, tree.source.contains(13) ? edit.1.replacing("\r\n", with: "\n").replacing("\n", with: "\r\n") : edit.1)
		}
	}

	func length(_ call: Call) -> Int { walk.span(call.node).count }

	/// The call whose name starts at an offset, nil for another use of the name.
	func call(at offset: Int) -> Call? {
		// `\App\run()` has its name after the namespace.
		guard let name = tree.nodes.indices.first(where: {
			tree.nodes[$0].kind == .name && walk.span($0).contains(offset)
		}), walk.parents[name] >= 0 else { return nil }
		let node = walk.parents[name], parts = tree.children(of: node)
		guard let list = tree.child(node, .argumentList) else { return nil }
		switch tree.nodes[node].kind {
		case .call where parts.first == name: return Call(node: node, name: name, list: list, receiver: nil)
		case .methodCall where parts.count > 1 && parts[1] == name:
			let before = tree.tokens[..<Int(tree.nodes[name].firstToken)].last { !$0.isTrivia }
			return before?.op == PHPOp.nullsafe ? nil : Call(node: node, name: name, list: list, receiver: parts[0])
		case .staticCall where parts.count > 1 && parts[1] == name: return Call(node: node, name: name, list: list, receiver: parts[0])
		default: return nil
		}
	}

	mutating func inline(_ callee: Callee, at call: Call) throws {
		try checkReach(callee, call)
		let arguments = try arguments(of: call, for: callee)
		let names = try rewrittenNames(callee, call)
		let isStatement = tree.nodes[walk.parents[call.node]].kind == .expressionStatement
		let scope = walk.scope(of: call.node)
		var used = Set(walk.variables(in: scope).map { "$" + $0 }).union(added[scope] ?? [])
		let direct = isStatement ? nil : assigned(call, callee)
		var edits = names
		var renamed: Set<String> = []

		func free(_ name: String) throws -> String {
			guard used.contains(name) else { return name }
			if callee.pinned.contains(name) { throw Refusal.place }
			let taken = used.union(callee.locals.keys).union(callee.parameters.map(\.name))
			var n = 2
			while taken.contains(name + "\(n)") { n += 1 }
			return name + "\(n)"
		}
		func replace(_ places: [Int], with name: String) {
			edits += places.map { (callee.code.walk.span($0), name) }
		}

		// The parameters: their values stand in the body, or a variable takes the value first.
		var lines: [String] = []
		let kept = keepsVariables(callee, arguments)
		for (at, parameter) in callee.parameters.enumerated() {
			let argument = arguments[at]
			if !kept.contains(at) {
				for place in parameter.places {
					let parent = callee.code.walk.parents[place]
					// `?->` skips the rest of the chain it stands in.
					let isChain = argument.text.contains("?->") && Callee.accesses.union([.arrayAccess, .call]).contains(callee.code.tree.nodes[parent].kind)
					let wraps = isChain || PHPInlining.needsParentheses(argument.kind, in: callee.code.tree.nodes[parent].kind, isFirst: callee.code.isFirst(place))
					edits.append((callee.code.walk.span(place), wraps ? "(\(argument.text))" : argument.text))
				}
				continue
			}
			var wanted = parameter.name
			if wanted == "$this" {
				if parameter.isPinned { throw Refusal.hidden }
				let type = PHPDefinition.short(callee.owner?.name ?? "object")
				wanted = "$" + type.prefix(1).lowercased() + type.dropFirst()
			}
			let name = try free(wanted)
			used.insert(name)
			renamed.insert(name)
			replace(parameter.places, with: name)
			lines.append("\(name) = \(argument.text);")
		}
		for (name, places) in callee.locals.sorted(by: { $0.key < $1.key }) {
			if let direct, name == direct.local { replace(places, with: direct.target); continue }
			let new = try free(name)
			used.insert(new)
			renamed.insert(new)
			if new != name { replace(places, with: new) }
		}
		// A closure's variable that the body never sets.
		if callee.pinned.contains(where: { $0 != "$this" && callee.locals[$0] == nil && !callee.parameters.map(\.name).contains($0) }) {
			throw Refusal.unsupportedBody
		}

		let holder = isStatement ? walk.parents[call.node] : try? walk.statement(holding: call.node)
		let indent = holder.map { code.indent(at: walk.span($0).lowerBound) } ?? ""
		if let range = callee.statements {
			lines.append(callee.code.render(range, edits, from: callee.code.indent(at: range.lowerBound), to: indent))
		}
		let value = callee.result.map { node in
			let range = callee.code.walk.span(node)
			let here = code.indent(at: walk.span(call.node).lowerBound)
			return callee.code.render(range, edits, from: callee.code.indent(at: range.lowerBound), to: here)
		}

		if isStatement, let holder {
			if let value, let result = callee.result, callee.code.tree.isImpure(result) || lines.isEmpty { lines.append(value + ";") }
			try replaceStatement(holder, with: lines, indent: indent, isSimple: callee.statements == nil)
		} else if direct != nil, let holder {
			try replaceStatement(holder, with: lines, indent: indent, isSimple: false)
		} else {
			guard let value, let result = callee.result else { throw Refusal.place }
			if !lines.isEmpty {
				guard let holder, code.runsFirst(call.node, in: holder) else { throw Refusal.place }
				insertions[walk.span(holder).lowerBound, default: ""] += lines.map { $0 + "\n" + indent }.joined()
			}
			let kind = resultKind(result, callee, arguments, kept)
			let parent = walk.parents[call.node]
			let isChain = value.contains("?->") && code.isFirst(call.node)
				&& Callee.accesses.union([.arrayAccess, .call]).contains(tree.nodes[parent].kind)
			let wraps = isChain || PHPInlining.needsParentheses(kind, in: tree.nodes[parent].kind, isFirst: code.isFirst(call.node))
			add(walk.span(call.node), wraps ? "(\(value))" : value, wraps ? .parenthesized : kind)
		}
		added[scope, default: []].formUnion(renamed)
		losesComments = losesComments || callee.hasLooseComments
	}

	/// The kind of the returned expression, which may be a parameter alone.
	private func resultKind(_ result: Int, _ callee: Callee, _ arguments: [Argument], _ kept: Set<Int>) -> PHPNodeKind {
		guard callee.code.tree.nodes[result].kind == .variable,
		      let at = callee.parameters.firstIndex(where: { $0.places.contains(result) }), !kept.contains(at) else {
			return callee.code.tree.nodes[result].kind
		}
		return arguments[at].kind
	}

	/// Edits inside the range are part of the new text.
	private mutating func add(_ range: Range<Int>, _ text: String, _ kind: PHPNodeKind) {
		replacements.removeAll { range.lowerBound <= $0.range.lowerBound && $0.range.upperBound <= range.upperBound }
		replacements.append((range, text, kind))
	}

	private mutating func replaceStatement(_ statement: Int, with lines: [String], indent: String, isSimple: Bool) throws {
		let isListed = [.file, .block, .caseClause, .defaultClause, .namespace].contains(tree.nodes[walk.parents[statement]].kind)
		// The statement of an `if` without braces.
		guard isListed || lines.count == 1 && isSimple else { throw Refusal.place }
		let span = walk.span(statement)
		let whole = lines.isEmpty && insertions[span.lowerBound] == nil ? PHPInlineVariable.removal(of: span, in: tree.source) : span
		add(whole, lines.joined(separator: "\n" + indent), .expressionStatement)
	}

	/// For `$x = call();` with a body that returns its own variable: the body can work with `$x` at once.
	private func assigned(_ call: Call, _ callee: Callee) -> (target: String, local: String)? {
		let assignment = walk.parents[call.node], parts = tree.children(of: assignment)
		guard tree.nodes[assignment].kind == .assignment, tree.nodes[walk.parents[assignment]].kind == .expressionStatement, parts.count == 2,
		      parts[1] == call.node, tree.nodes[parts[0]].kind == .variable,
		      tree.tokens[Int(tree.nodes[parts[0]].endToken)...].first(where: { !$0.isTrivia }).map({ tree.text(of: $0) }) == "=",
		      let result = callee.result, callee.code.tree.nodes[result].kind == .variable else { return nil }
		let target = tree.text(of: parts[0]), local = callee.code.tree.text(of: result)
		guard callee.locals[local] != nil, !callee.pinned.contains(local), !callee.pinned.contains(target), target != "$this",
		      !walk.variables(in: call.node).contains(String(target.dropFirst())) else { return nil }
		return (target, local)
	}

	// MARK: Reach

	/// Whether the body means the same at the place of the call.
	private func checkReach(_ callee: Callee, _ call: Call) throws {
		if callee.namesFile, callee.code.path != code.path { throw Refusal.hidden }
		guard let type = callee.type else { return }
		let receiver = call.receiver.map { tree.text(of: $0).lowercased() } ?? ""
		let isRelative = ["$this", "self", "static", "parent"].contains(receiver)
		if callee.code.path == code.path, code.type(around: call.node) == type {
			// `Foo::make()` leaves out which subclass is meant.
			if callee.namesStatic, !isRelative { throw Refusal.hidden }
			return
		}
		guard !callee.namesClass, let members = callee.members, let owner = callee.owner else { throw Refusal.hidden }
		func names(_ isIncluded: (PHPSymbol) -> Bool) -> Set<String> { Set(owner.members.filter(isIncluded).map { $0.name.lowercased() }) }
		if isRelative {
			if !members.all.isDisjoint(with: names { $0.modifiers.contains(.private) }) { throw Refusal.hidden }
		} else {
			let hidden = names { !$0.modifiers.isDisjoint(with: [.private, .protected]) }
			guard members.all.isDisjoint(with: hidden), members.own.isSubset(of: names { _ in true }) else { throw Refusal.hidden }
		}
	}

	/// Names of classes, functions and constants that mean something else at the place of the call, written in full.
	private func rewrittenNames(_ callee: Callee, _ call: Call) throws -> [(range: Range<Int>, text: String)] {
		let from = callee.code
		var home = from.finder(at: callee.node)
		let here = code.finder(at: call.node)
		var result: [(range: Range<Int>, text: String)] = []
		let block = from.tree.child(callee.node, .block).map(from.walk.span) ?? 0..<0
		for node in from.nodes(in: block) where [.name, .namedType].contains(from.tree.nodes[node].kind) {
			if let new = try rewritten(node, from, &home, here) { result.append((from.walk.span(node), new)) }
		}
		return result
	}

	private func rewritten(_ node: Int, _ from: PHPCode, _ home: inout PHPDefinition, _ here: PHPDefinition) throws -> String? {
		let text = from.tree.text(of: node), word = text.lowercased()
		let parent = from.walk.parents[node], kind = from.tree.nodes[parent].kind, isFirst = from.isFirst(node)
		let builtIn: Set<String> = [
			"self", "static", "parent", "true", "false", "null", "int", "string", "bool", "float", "array", "mixed", "iterable", "callable", "object",
			"void", "never", "isset", "empty", "exit", "die", "print",
		]
		if builtIn.contains(word) || word.hasPrefix("__") || text.hasPrefix("\\") { return nil }
		if [.namedType, .closureUse].contains(kind) { return nil } // the name inside of a type that is looked at itself
		if Callee.accesses.contains(kind), !isFirst { return nil }
		if kind == .argument, isFirst, from.tree.children(of: parent).count > 1 { return nil }
		let before = from.tree.tokens[..<Int(from.tree.nodes[node].firstToken)].last { !$0.isTrivia }.map { from.tree.text(of: $0).lowercased() }
		let isClass = from.tree.nodes[node].kind == .namedType || kind == .newExpression || before == "instanceof"
			|| [.staticCall, .classConstFetch, .staticPropertyFetch].contains(kind) || kind == .attribute
		if isClass {
			let full = home.scope.resolveClass(text)
			return here.scope.resolveClass(text).lowercased() == full.lowercased() ? nil : "\\" + full
		}
		let space: PHPIndex.Space = kind == .call && isFirst ? .function : .constant
		let there = home.scope.candidates(text, in: space), now = here.scope.candidates(text, in: space)
		guard there != now else { return nil }
		// The first one that is declared, else the built-in one.
		func meant(_ names: [String]) -> String { names.first { !from.index.declarations(of: $0, in: space).isEmpty } ?? names.last ?? text }
		return meant(there) == meant(now) ? nil : "\\" + meant(there)
	}

	// MARK: Arguments

	/// The value of each parameter, `$this` included.
	private func arguments(of call: Call, for callee: Callee) throws -> [Argument] {
		var given: [String: Int] = [:]
		let names = callee.parameters.map(\.name).filter { $0 != "$this" }
		for (at, part) in tree.children(of: call.list).enumerated() {
			var name = at < names.count ? names[at] : nil
			var value = part
			if tree.nodes[part].kind == .argument {
				let inner = tree.children(of: part)
				guard !tree.nodes[part].modifiers.contains(.variadic), inner.count == 2 else { throw Refusal.arguments }
				name = "$" + tree.text(of: inner[0])
				value = inner[1]
			}
			guard let name, names.contains(name), given.updateValue(value, forKey: name) == nil else { throw Refusal.arguments }
		}
		// `foo(...)` makes a closure.
		if given.isEmpty, tree.text(of: call.list).contains("...") { throw Refusal.arguments }
		return try callee.parameters.map { parameter in
			if parameter.name == "$this" {
				guard let receiver = call.receiver, tree.nodes[call.node].kind == .methodCall else {
					return Argument(text: "$this", kind: .variable, isStable: true, isVariable: true, isImpure: false, assigns: false)
				}
				return argument(receiver, in: code)
			}
			if let node = given[parameter.name] { return argument(node, in: code) }
			guard let value = parameter.value else { throw Refusal.arguments }
			let from = callee.code
			var home = from.finder(at: callee.node)
			let here = code.finder(at: call.node)
			var edits: [(range: Range<Int>, text: String)] = []
			for node in from.nodes(in: from.walk.span(value)) where from.tree.nodes[node].kind == .name {
				if let new = try rewritten(node, from, &home, here) { edits.append((from.walk.span(node), new)) }
			}
			let plain = argument(value, in: from)
			let text = from.render(from.walk.span(value), edits, from: "", to: "")
			return Argument(text: text, kind: plain.kind, isStable: plain.isStable, isVariable: false, isImpure: plain.isImpure, assigns: false)
		}
	}

	private func argument(_ node: Int, in from: PHPCode) -> Argument {
		let span = from.walk.span(node)
		var text = from.text(node), kind = from.tree.nodes[node].kind
		if from.path == code.path {
			// Calls inside of it that are already replaced.
			text = from.render(span, replacements.map { ($0.range, $0.text) }, from: "", to: "")
			kind = replacements.first { $0.range == span }?.kind ?? kind
		}
		return Argument(text: text, kind: kind, isStable: isStable(node, from), isVariable: kind == .variable,
		                isImpure: from.tree.isImpure(node), assigns: from.walk.hasSideEffects(node))
	}

	/// Made only of literals, constants and variables, by operators that cannot fail.
	private func isStable(_ node: Int, _ from: PHPCode) -> Bool {
		var stack = [node]
		while let at = stack.popLast() {
			let children = from.tree.children(of: at), text = from.text(at)
			switch from.tree.nodes[at].kind {
			case .literal, .name, .variable, .parenthesized, .ternary, .arrayLiteral, .classConstFetch, .interpolatedString: break
			case .arrayElement: if text.contains("&") || text.hasPrefix("...") { return false }
			case .binary:
				let op = children.first.flatMap { first in from.tree.tokens[Int(from.tree.nodes[first].endToken)...].first { !$0.isTrivia } }
				if let op, ["/", "%", "**", "<<", ">>", "|>"].contains(from.tree.text(of: op)) { return false }
			case .unary: guard let sign = text.first, "!-+~".contains(sign), !text.hasPrefix("--"), !text.hasPrefix("++") else { return false }
			default: return false
			}
			stack += children
		}
		return true
	}

	/// The parameters that stay variables, with the value assigned before the body.
	private func keepsVariables(_ callee: Callee, _ arguments: [Argument]) -> Set<Int> {
		var kept: Set<Int> = []
		/// Values that may go to one place, where they run in the same order as in the call.
		var moving: [Int] = []
		let hasEffects = arguments.contains(where: \.isImpure)
		for (at, parameter) in callee.parameters.enumerated() {
			let argument = arguments[at]
			if parameter.places.isEmpty, !parameter.isPinned {
				if argument.isImpure { kept.insert(at) }
			} else if parameter.isChanged || parameter.isPinned && !(argument.isVariable && argument.text == parameter.name) {
				kept.insert(at)
			} else if parameter.needsVariable, !argument.isVariable {
				kept.insert(at)
			} else if argument.text != "$this", !argument.isStable || arguments.contains(where: \.assigns) {
				moving.append(at)
			}
		}
		guard !moving.isEmpty else { return kept }
		let from = callee.code
		let isOrdered = !arguments.contains(where: \.assigns) && !kept.contains { arguments[$0].isImpure } && moving.allSatisfy { at in
			guard callee.parameters[at].places.count == 1, let holder = try? from.walk.statement(holding: callee.parameters[at].places[0]) else { return false }
			// Only what runs first, right after the call.
			let isStart = callee.first.map { $0 == holder } ?? (from.tree.nodes[holder].kind == .returnStatement)
			return isStart && from.runsFirst(callee.parameters[at].places[0], in: holder, onlyReads: !hasEffects)
		}
		let starts = moving.compactMap { callee.parameters[$0].places.first.map { from.walk.span($0).lowerBound } }
		return isOrdered && starts == starts.sorted() ? kept : kept.union(moving)
	}
}
