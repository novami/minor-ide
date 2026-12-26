import Foundation

/// Changes the parameters of a function, method or constructor and every call that certainly
/// means it. The parameters are given as the text of the list. A parameter is the same one
/// when it keeps its variable, so a rename is not a change of signature (use Rename).
/// Calls with unpacked or first-class arguments are refused, dynamic calls stay as they are.
nonisolated public struct PHPChangeSignature: Sendable {
	public enum Refusal: Error, Equatable {
		/// No function, method or constructor here.
		case unknown
		/// Declared by PHP, a package or a file outside the project.
		case outsideProject
		/// Magic methods and variadic parameters.
		case unsupported
		/// The text is not a list of parameters.
		case invalidList
		/// A new parameter that calls cannot leave out.
		case needsDefault(String)
		/// The body uses a variable that would be removed or added.
		case inUse(String)
		/// Overriding methods declare other parameters.
		case differs
		/// A constructor that subclasses inherit.
		case hasSubclasses
		/// Calls with unpacked arguments, a named one for a removed parameter, or too many arguments.
		case unsupportedCalls(Int)
		/// A comment between the items of a list that would be lost.
		case comments
		/// A type or default value with names the other places cannot see.
		case needsQualified
		/// An argument that does something would be dropped or run in another order.
		case sideEffects
		/// A call without an argument for a parameter that has no default.
		case missingArgument
	}

	public struct Edit: Equatable, Sendable {
		public let range: Range<Int32>
		public let text: String
	}

	public struct Plan: Equatable, Sendable {
		/// By file, in no order.
		public let edits: [String: [Edit]]
		/// What the edits replace, lowercase (to check the files did not change).
		public let replaced: Set<String>
		/// Promoted parameters changed their order, so their properties do too.
		public let reordersProperties: Bool
		/// Calls that may mean the function, with their new arguments.
		public var possible: [PossibleChange] = []
	}

	public struct Parameter: Equatable, Sendable {
		/// With `$`.
		public let name: String
		public let text: String
		public let defaultText: String?
		let promoted: Bool
		let variadic: Bool
	}

	public struct Argument: Equatable, Sendable {
		/// As written, with the label of a named argument.
		var written: String { name.map { $0.dropFirst() + ": " + text } ?? text }
		let text: String
		/// Where the expression is, from the bracket on.
		var offset: Range<Int> = 0..<0
		/// The parameter of a named argument, with `$`.
		let name: String?
		/// It calls, assigns or creates something, so it must run once and in order.
		let impure: Bool

		/// The argument with edits made inside its expression, which are ranges from the bracket on.
		func applying(_ edits: [(range: Range<Int>, text: String)]) -> Argument {
			var bytes = Array(text.utf8)
			for edit in edits.sorted(by: { $0.range.lowerBound > $1.range.lowerBound })
			where edit.range.lowerBound >= offset.lowerBound && edit.range.upperBound <= offset.upperBound {
				bytes.replaceSubrange((edit.range.lowerBound - offset.lowerBound)..<(edit.range.upperBound - offset.lowerBound),
				                      with: Array(edit.text.utf8))
			}
			return Argument(text: String(decoding: bytes, as: UTF8.self), offset: offset, name: name, impure: impure)
		}
	}

	/// What lies between the brackets of a declaration or of a call.
	struct Site: Sendable {
		let inner: Range<Int32>
		let text: String
		/// The arguments of a call, nil for a declaration.
		let arguments: [Argument]?
		/// The parameters of a declaration.
		var parameters: [Parameter]?
		/// The doc comment of a declaration.
		var doc: (range: Range<Int32>, text: String)?
		/// A call found by its name only.
		var guessed = false
		/// Written in a NEON file.
		var neon = false
		/// A comment stands between its items.
		var hasComments = false
	}

	public let name: String
	/// The asked file.
	let path: String
	public let parameters: [Parameter]
	/// The parameters as one line.
	public var list: String { parameters.map(\.text).joined(separator: ", ") }
	/// Places that may or may not mean the function, a call with its arguments.
	private let possible: [(place: PossiblePlace, site: Site?)]
	/// How many more there are that cannot be shown.
	public let hidden: Int
	/// All of them.
	public var uncertain: Int { possible.count + hidden }
	/// Calls on a type nobody knows that were changed, because no other method is called like this.
	public let byName: Int
	/// Files with some of the hidden ones.
	public let checks: [String]
	/// By file.
	let sites: [String: [Site]]
	/// Variables written in the bodies.
	private let used: Set<String>
	/// Calls whose arguments are unpacked or left out (`f(...)`), which only stay right when parameters are appended.
	private let opaque: Int
	/// A body reads all its arguments, also the ones it does not declare.
	private let readsArguments: Bool

	/// The files that change.
	public var paths: Set<String> { Set(sites.keys).union(possible.map(\.place.path)) }

	public static func prepare(at offset: Int, source: [UInt8], path: String, index: PHPIndex,
	                           files: [String], read: @escaping (String) -> [UInt8]?) throws -> PHPChangeSignature {
		let reading = PHPReading(path, source, index: index)
		guard reading.isPHP else { throw Refusal.unknown }
		var finder = PHPDefinition(index: index, path: path, unsaved: read, tree: PHPParser.parse(reading.source))
		finder.parsed[path] = PHPSymbolCollector.symbols(in: finder.tree)
		var found = finder.find(at: offset)
		if found.isEmpty { found = finder.header(at: offset, path: path) }
		guard let first = found.first else { throw Refusal.unknown }
		let own = Set(files)
		guard found.allSatisfy({ own.contains($0.path) }) else { throw Refusal.outsideProject }
		let code = files.filter { !PHPReading.isNEON($0) && !PHPReading.isLatte($0) }
		let family = Hierarchy(files: code, index: index, read: read)

		// What is declared, and what names its calls.
		var targets = Set(found.map { PHPUsages.Target(path: $0.path, start: $0.symbol.nameRange.lowerBound) })
		var wanted = PHPDefinition.short(first.symbol.name).lowercased()
		var isConstructor = false
		var classTargets: Set<PHPUsages.Target> = []
		switch first.symbol.kind {
		case .function:
			break
		case .method:
			if wanted.hasPrefix("__"), wanted != "__construct" { throw Refusal.unsupported }
			if wanted == "__construct" {
				guard let owner = finder.owner(of: first) else { throw Refusal.unknown }
				isConstructor = true
				wanted = PHPDefinition.short(owner.symbol.name).lowercased()
				classTargets = [.init(path: owner.path, start: owner.symbol.nameRange.lowerBound)]
				if family.hasSubclass(owner.symbol.name) { throw Refusal.hasSubclasses }
			} else {
				_ = try family.expand(&targets, kind: .method, name: PHPDefinition.short(first.symbol.name), own: own)
			}
		case .classType:
			guard let constructor = first.symbol.members.first(where: { $0.name.lowercased() == "__construct" }) else {
				throw Refusal.unknown
			}
			isConstructor = true
			classTargets = [.init(path: first.path, start: first.symbol.nameRange.lowerBound)]
			targets = [.init(path: first.path, start: constructor.nameRange.lowerBound)]
			if family.hasSubclass(first.symbol.name) { throw Refusal.hasSubclasses }
		default:
			throw Refusal.unknown
		}

		var sites: [String: [Site]] = [:]
		// A `__call` that throws or passes the name and the arguments on keeps the meaning of a call by name. The one of `Nette\SmartObject` also reaches `on…` properties.
		let magic = Self.hasOpaqueMagicCall(index: index, allowingSmartObject: !wanted.hasPrefix("on"), read: read)
		let unique = !isConstructor && first.symbol.kind == .method && !magic
			&& !index.declaresMethod(named: wanted, besides: targets)
		var byName = 0
		var checks: [String] = []
		let templates = files.filter { PHPReading.isLatte($0) }
		var used: Set<String> = []
		var possible: [(place: PossiblePlace, site: Site?)] = []
		var hidden = 0
		var opaque = 0
		var readsArguments = false
		var parsed = finder.parsed
		var declared: [[Parameter]] = []
		var primary: [Parameter]?
		let primaryStart = isConstructor ? targets.first?.start : first.symbol.nameRange.lowerBound
		for file in (code + templates).sorted() {
			guard let text = file == path ? source : read(file) else { continue }
			let view = PHPReading(file, text, index: index)
			let tree = file == path ? finder.tree : PHPParser.parse(view.source)
			var other = PHPDefinition(index: index, path: file, unsaved: read, tree: tree)
			other.parsed = parsed
			other.parsed[file] = PHPSymbolCollector.symbols(in: tree)
			(other.followsTraitUsers, other.needsAllTraitUsers) = (true, true)
			parsed = other.parsed
			let declarations = tree.declarations(of: targets, in: file)
			guard !declarations.isEmpty || PHPUsages.contains(text, Array(wanted.utf8)) else { continue }
			var places: [Int: Site] = [:]
			var skip: Set<Int> = []
			for node in declarations {
				guard let list = tree.child(node, .parameterList), var site = tree.site(of: list, arguments: nil),
				      let parameters = Self.parameters(of: site.text) else { throw Refusal.unsupported }
				if parameters.contains(where: \.variadic) { throw Refusal.unsupported }
				declared.append(parameters)
				if file == found.first?.path || isConstructor, let name = tree.significant(before: Int(tree.nodes[list].firstToken)),
				   tree.tokens[name].start == primaryStart { primary = parameters }
				site.parameters = parameters
				site.doc = tree.doc(before: node)
				places[list] = site
				used.formUnion(tree.variables(in: node, except: list))
				readsArguments = readsArguments || tree.readsArguments(in: node)
				skip.insert(Int(tree.nodes[list].firstToken))
			}
			let calls = isConstructor ? classTargets : targets
			let matches = other.matches(of: calls, named: [wanted], access: isConstructor ? [] : [.methodCall, .staticCall])
			func note(_ range: Range<Int32>, _ reason: PossiblePlace.Reason, _ site: Site? = nil) {
				guard let range = view.original([range]).first, Int(range.upperBound) <= text.count else { return hidden += 1 }
				possible.append((PossiblePlace(path: file, range: range, reason: reason), site))
			}
			let guessed = Set(unique ? matches.unknownNames : [])
			let lists = tree.argumentLists
			let ends = tree.tokenEnds
			let imports = tree.importedRanges
			/// Where the template spells the brackets of a call.
			func written(_ site: Site) -> Site? {
				guard let latte = view.latte else { return site }
				guard let inner = latte.original(site.inner), Int(inner.upperBound) <= text.count,
				      Array(text[Int(inner.lowerBound)..<Int(inner.upperBound)]) == Array(site.text.utf8) else { return nil }
				return Site(inner: inner, text: site.text, arguments: site.arguments)
			}
			let unknown = unique ? [] : matches.unknownNames.map { ($0, PossiblePlace.Reason.unknownType) }
			for (range, reason) in unknown + (isConstructor ? [] : matches.mixed.map { ($0.range, .elsewhere) }) {
				let list = ends[range.upperBound].flatMap { tree.significant(after: $0) }.flatMap { lists[$0] }
				let site = list.flatMap { list in tree.arguments(of: list).flatMap { tree.site(of: list, arguments: $0) } }
				note(range, reason, site.flatMap(written))
			}
			for usage in matches.sure + (isConstructor ? matches.mixed : []) + guessed.map({ PHPUsages.Usage(path: file, range: $0) }) {
				guard let token = ends[usage.range.upperBound], !imports.contains(where: { $0.contains(Int32(token)) })
				else { continue }
				let next = tree.significant(after: token)
				if let next, skip.contains(Int(next)) { continue }
				if isConstructor {
					guard let before = tree.significant(before: token), tree.isWord(before, "new") else { continue }
				}
				guard let open = next, let list = lists[open] else {
					// Declarations are handled above, other mentions of a class are not calls.
					if !isConstructor, !tree.isDeclarationName(token) { note(usage.range, .elsewhere) }
					continue
				}
				if matches.mixed.contains(where: { $0.range == usage.range }) {
					note(usage.range, .elsewhere)
					continue
				}
				if let arguments = tree.arguments(of: list), var site = tree.site(of: list, arguments: arguments) {
					// A call in a template is edited where the template spells it.
					guard let place = written(site) else {
						hidden += 1
						continue
					}
					site = place
					if guessed.contains(usage.range) {
						byName += 1
						site.guessed = true
					}
					places[list] = site
				} else {
					opaque += 1
				}
			}
			if isConstructor, !declarations.isEmpty { hidden += tree.dynamicNew }
			// A name in a string may be a callable.
			if !isConstructor {
				for token in tree.tokens where token.kind == .string {
					let written = tree.text(of: token).dropFirst().dropLast().lowercased()
					guard written == wanted || written.hasSuffix("::" + wanted) else { continue }
					note(token.start..<token.end, .text)
				}
			}
			if !places.isEmpty { sites[file] = Array(places.values) }
		}
		// The classes whose members the NEON files may call, and the class whose constructor they may call.
		let named = isConstructor ? wanted : nil
		let method = isConstructor || first.symbol.kind != .method ? nil : wanted
		var classes: Set<String> = []
		for target in targets {
			let symbols = finder.parsed[target.path] ?? index.symbols(in: target.path)
			for type in symbols where type.members.contains(where: { $0.nameRange.lowerBound == target.start }) {
				classes.insert(type.name.lowercased())
			}
		}
		for file in files where PHPReading.isNEON(file) {
			guard let text = read(file), PHPUsages.contains(text, Array(wanted.utf8)) else { continue }
			let neon = Self.neonSites(
				in: text, constructor: named, method: method, classes: classes, unique: unique,
				returns: { family.returnClass(of: $1, in: $0) }, isInterface: { family.isInterface($0) },
				derives: { classes.contains($0) || family.derives($0, from: classes) })
			if !neon.sites.isEmpty { sites[file] = neon.sites }
			byName += neon.guessed
			let bare = max(0, (method.map { NEONNames(source: text).calls(of: $0).count } ?? 0) - neon.resolved)
			hidden += neon.unclear + bare
			if neon.unclear + bare > 0, checks.count < 8 { checks.append(file) }
		}
		guard let parameters = primary ?? declared.first else { throw Refusal.unknown }
		// Declarations of the family may differ in types and defaults, not in the variables.
		if declared.contains(where: { $0.map(\.name) != parameters.map(\.name) }) { throw Refusal.differs }
		// PHP rejects a repeated name and the calls could not be matched to it.
		if Set(parameters.map(\.name)).count != parameters.count { throw Refusal.unsupported }
		return PHPChangeSignature(name: PHPDefinition.short(first.symbol.name), path: path, parameters: parameters, possible: possible, hidden: hidden,
		                          byName: byName, checks: checks,
		                          sites: sites, used: used, opaque: opaque, readsArguments: readsArguments)
	}

	/// The parameters written in `list`, nil when it is not a list.
	static func parameters(of list: String) -> [Parameter]? {
		let tree = PHPParser.parse(Array("<?php function f(\(list)\n) {}".utf8))
		guard tree.diagnostics.isEmpty, let function = tree.child(0, .function),
		      let parameters = tree.child(function, .parameterList) else { return nil }
		var result: [Parameter] = []
		for node in tree.children(of: parameters, .parameter) {
			guard let variable = tree.child(node, .variable) else { return nil }
			let parts = tree.children(of: node)
			let value = parts.drop { $0 != variable }.dropFirst().first { tree.nodes[$0].kind != .propertyHook }
			let modifiers = tree.nodes[node].modifiers
			result.append(Parameter(name: tree.text(of: variable), text: tree.text(of: node),
			                        defaultText: value.map { tree.text(of: $0) },
			                        promoted: !modifiers.isDisjoint(with: [.public, .protected, .private, .readonly]),
			                        variadic: modifiers.contains(.variadic)))
		}
		return result
	}

	/// The changes for the parameters in `list`. Throws when it cannot be used.
	public func plan(to list: String) throws -> Plan {
		guard let new = Self.parameters(of: list), Set(new.map(\.name)).count == new.count else { throw Refusal.invalidList }
		if new.contains(where: \.variadic) { throw Refusal.unsupported }
		let old = parameters
		let oldIndex = Dictionary(uniqueKeysWithValues: old.enumerated().map { ($1.name, $0) })
		for parameter in new where oldIndex[parameter.name] == nil {
			guard parameter.defaultText != nil else { throw Refusal.needsDefault(parameter.name) }
			if used.contains(parameter.name) { throw Refusal.inUse(parameter.name) }
		}
		let kept = Set(new.map(\.name))
		for parameter in old where !kept.contains(parameter.name) {
			if parameter.promoted || used.contains(parameter.name) { throw Refusal.inUse(parameter.name) }
		}
		if new.map(\.text) == old.map(\.text) { return Plan(edits: [:], replaced: [], reordersProperties: false) }
		// Unpacked arguments stay right only when the old parameters keep their places.
		if opaque > 0, !new.map(\.name).starts(with: old.map(\.name)) { throw Refusal.unsupportedCalls(opaque) }

		// Names written into other files are read there.
		let files = Set(sites.filter { $0.value.contains { $0.arguments == nil } }.keys)
		if files.count > 1 {
			for parameter in new where oldIndex[parameter.name].map({ old[$0].text != parameter.text }) ?? true {
				if Self.hasNames(parameter.text) { throw Refusal.needsQualified }
			}
		}

		var edits: [String: [Edit]] = [:]
		var replaced: Set<String> = []
		for (file, places) in sites {
			// What each place becomes. A call inside another call is part of the outer one.
			var done: [(site: Site, text: String)] = []
			for site in places.sorted(by: { $0.inner.count < $1.inner.count }) {
				guard let arguments = site.arguments else {
					// A declaration keeps its own type for a parameter the text did not change.
					let parts = new.map { parameter in
						let same = old.first { $0.name == parameter.name }?.text == parameter.text
						return same ? site.parameters?.first { $0.name == parameter.name }?.text ?? parameter.text : parameter.text
					}
					if site.hasComments { throw Refusal.comments }
					done.append((site, Self.layout(parts, replacing: site.text)))
					if let doc = site.doc, let text = Self.doc(doc.text, old: old, new: new), text != doc.text {
						replaced.insert(doc.text.lowercased())
						edits[file, default: []].append(Edit(range: doc.range, text: text))
					}
					continue
				}
				if site.guessed, !Self.fits(arguments, old) { continue }
				let plain = try Self.arguments(arguments, old: old, new: new, oldIndex: oldIndex, readsArguments: readsArguments, neon: site.neon)
				if plain == arguments.map(\.written) { continue }
				if site.hasComments { throw Refusal.comments }
				let base = Int(site.inner.lowerBound)
				let inside = done.filter { site.inner.lowerBound <= $0.site.inner.lowerBound && $0.site.inner.upperBound <= site.inner.upperBound }
				let moved = inside.map { (range: (Int($0.site.inner.lowerBound) - base)..<(Int($0.site.inner.upperBound) - base), text: $0.text) }
				let parts = try Self.arguments(arguments.map { $0.applying(moved) }, old: old, new: new, oldIndex: oldIndex,
				                               readsArguments: readsArguments, neon: site.neon)
				done.removeAll { done in inside.contains { $0.site.inner == done.site.inner } }
				done.append((site, Self.layout(parts, replacing: site.text)))
			}
			for (site, text) in done {
				replaced.insert(site.text.lowercased())
				edits[file, default: []].append(Edit(range: site.inner, text: text))
			}
		}
		let promoted = { (list: [Parameter]) in list.filter { $0.promoted && oldIndex[$0.name] != nil }.map(\.name) }
		return Plan(edits: edits, replaced: replaced, reordersProperties: promoted(old) != promoted(new),
		            possible: possible(new, oldIndex: oldIndex, besides: edits))
	}

	/// The new arguments of the calls that may mean the function. Those that stay right as they are, are left out.
	private func possible(_ new: [Parameter], oldIndex: [String: Int], besides edits: [String: [Edit]]) -> [PossibleChange] {
		var taken = edits.mapValues { $0.map(\.range) }
		return possible.compactMap { place, site in
			guard let site, let arguments = site.arguments, Self.fits(arguments, parameters), !site.hasComments,
			      let parts = try? Self.arguments(arguments, old: parameters, new: new, oldIndex: oldIndex, readsArguments: readsArguments, neon: false)
			else { return PossibleChange(place: place, text: nil) }
			if parts == arguments.map(\.written) { return nil }
			// A call inside of another one would change the same text.
			if taken[place.path]?.contains(where: { $0.overlaps(site.inner) || $0 == site.inner }) == true { return PossibleChange(place: place, text: nil) }
			taken[place.path, default: []].append(site.inner)
			return PossibleChange(place: PossiblePlace(path: place.path, range: site.inner, reason: place.reason), text: Self.layout(parts, replacing: site.text))
		}.sorted { ($0.place.path, $0.place.range.lowerBound) < ($1.place.path, $1.place.range.lowerBound) }
	}

	private static let neonValue = #"^(-?[0-9][0-9._]*|'[^']*'|"[^"]*"|true|false|null|\[\]|[A-Za-z_\\]+::[A-Za-z_]+)$"#

	/// Whether a call with these arguments can be a call of the function.
	private static func fits(_ arguments: [Argument], _ old: [Parameter]) -> Bool {
		arguments.contains { $0.name != nil } || (arguments.count >= old.filter { $0.defaultText == nil }.count && arguments.count <= old.count)
	}

	/// Whether the text names a type, constant or class that another file may not see by this name.
	static func hasNames(_ text: String) -> Bool {
		let tree = PHPParser.parse(Array("<?php \(text);".utf8))
		let plain: Set<String> = ["true", "false", "null", "int", "string", "bool", "float", "array", "mixed", "iterable", "callable",
		                          "object", "void", "never", "public", "protected", "private", "readonly"]
		return tree.tokens.contains {
			($0.kind == .ident || $0.kind == .name) && !plain.contains(tree.text(of: $0).lowercased()) && !tree.text(of: $0).hasPrefix("\\")
		}
	}

	/// The arguments of a call for the new parameters. Named ones stay named.
	private static func arguments(_ arguments: [Argument], old: [Parameter], new: [Parameter],
	                              oldIndex: [String: Int], readsArguments: Bool, neon: Bool) throws -> [String] {
		let positional = arguments.filter { $0.name == nil }
		// Arguments beyond the parameters are dead unless the body reads them all.
		let extras = arguments.dropFirst(old.count)
		if !extras.isEmpty, readsArguments { throw Refusal.unsupportedCalls(1) }
		if extras.contains(where: \.impure) { throw Refusal.sideEffects }
		var named: [String: Int] = [:]
		for (at, argument) in arguments.enumerated() {
			guard let label = argument.name else { continue }
			guard oldIndex[label] != nil, named.updateValue(at, forKey: label) == nil else { throw Refusal.unsupportedCalls(1) }
		}
		let kept = Set(new.map(\.name))
		// Where each parameter gets its argument from.
		func source(_ name: String) -> Int? {
			guard let at = oldIndex[name] else { return nil }
			return named[name] ?? (at < positional.count ? at : nil)
		}
		for (at, argument) in arguments.enumerated() where at < old.count {
			let name = argument.name ?? old[at].name
			if !kept.contains(name), argument.impure { throw Refusal.sideEffects }
		}
		var slots: [(text: String, given: Bool, label: Bool, skippable: Bool, from: Int?)] = []
		for parameter in new {
			guard let at = oldIndex[parameter.name] else {
				slots.append((parameter.defaultText ?? "", false, false, true, nil))
				continue
			}
			if let from = source(parameter.name) {
				slots.append((arguments[from].text, true, arguments[from].name != nil, false, from))
			} else {
				guard let value = old[at].defaultText else { throw Refusal.missingArgument }
				slots.append((value, false, false, normalized(value) == parameter.defaultText.map(normalized), nil))
			}
		}
		// Arguments that run must keep their order.
		let order = slots.compactMap { slot in slot.from.flatMap { arguments[$0].impure ? $0 : nil } }
		if order != order.sorted() { throw Refusal.sideEffects }
		while let last = slots.last, !last.given, last.skippable { slots.removeLast() }
		// A default written into a call is read where the call is.
		if slots.contains(where: { !$0.given && Self.hasNames($0.text) }) { throw Refusal.needsQualified }
		// NEON reads plain values only.
		if neon, slots.contains(where: { !$0.given && $0.text.range(of: Self.neonValue, options: .regularExpression) == nil }) {
			throw Refusal.unsupportedCalls(1)
		}
		var result: [String] = []
		// After the first named argument, or the first one left out, the rest is named too.
		let start = slots.contains { $0.label } ? slots.firstIndex { $0.label || (!$0.given && $0.skippable) } : nil
		for (at, (slot, parameter)) in zip(slots, new).enumerated() {
			if let start, at >= start {
				if !slot.given, slot.skippable { continue }
				result.append(parameter.name.dropFirst() + ": " + slot.text)
			} else {
				result.append(slot.text)
			}
		}
		return result
	}

	/// The doc comment with its `@param` blocks for the new parameters, nil when it cannot be told.
	/// A block is the tag and the lines that continue it.
	private static func doc(_ text: String, old: [Parameter], new: [Parameter]) -> String? {
		let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
		guard lines.count > 1 else { return nil }
		func body(_ line: String) -> String { line.trimmingCharacters(in: CharacterSet(charactersIn: " \t*/")) }
		var found: [(range: Range<Int>, name: String)] = []
		for (at, line) in lines.enumerated() where body(line).hasPrefix("@param") {
			guard let range = line.range(of: #"\$[A-Za-z_][A-Za-z0-9_]*"#, options: .regularExpression) else { return nil }
			var end = at + 1
			while end < lines.count - 1, !body(lines[end]).isEmpty, !body(lines[end]).hasPrefix("@") { end += 1 }
			// The closing line belongs to no block.
			if end == lines.count - 1, !body(lines[end]).isEmpty || !lines[end].contains("*/") { return nil }
			found.append((at..<end, String(line[range])))
		}
		let names = new.map(\.name)
		// A name may have more blocks, such as `@param` and `@param-out`, which stay together.
		let order = names.flatMap { name in found.filter { $0.name == name } }
		var result: [String] = []
		var next = 0
		var at = 0
		while at < lines.count {
			if let block = found.first(where: { $0.range.lowerBound == at }) {
				if names.contains(block.name) {
					result += lines[order[next].range]
					next += 1
				}
				at = block.range.upperBound
			} else {
				result.append(lines[at])
				at += 1
			}
		}
		return found.isEmpty ? nil : result.joined(separator: "\n")
	}

	private static func normalized(_ text: String) -> String {
		text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
	}

	/// The arguments of the call written at token `at` (the name) of a NEON file, nil when they cannot be told.
	private static func neonCall(_ tokens: [NEONParser.Token], at: Int, in source: [UInt8]) -> Site? {
		let opening = Set("([{".utf8), closing = Set(")]}".utf8)
		var depth = 0
		var close: Int?
		var cuts: [Range<Int>] = []
		var start = tokens[at + 1].range.upperBound
		for k in (at + 1)..<tokens.count {
			if case .char(let c) = tokens[k].kind {
				if opening.contains(c) { depth += 1 }
				if closing.contains(c) { depth -= 1 }
				if c == UInt8(ascii: ","), depth == 1 {
					cuts.append(start..<tokens[k].range.lowerBound)
					start = tokens[k].range.upperBound
				}
				if depth == 0 { close = k; break }
			} else if tokens[k].kind == .newline, depth == 1 {
				cuts.append(start..<tokens[k].range.lowerBound)
				start = tokens[k].range.upperBound
			}
		}
		guard let close else { return nil }
		let inner = tokens[at + 1].range.upperBound..<tokens[close].range.lowerBound
		// A comment would be lost.
		guard !source[inner].contains(UInt8(ascii: "#")) else { return nil }
		cuts.append(start..<inner.upperBound)
		var arguments: [Argument] = []
		for cut in cuts {
			var range = cut
			while range.lowerBound < range.upperBound, source[range.lowerBound] == 32 || source[range.lowerBound] == 9
				|| source[range.lowerBound] == 10 || source[range.lowerBound] == 13 { range = (range.lowerBound + 1)..<range.upperBound }
			while range.lowerBound < range.upperBound, [32, 9, 10, 13].contains(source[range.upperBound - 1]) {
				range = range.lowerBound..<(range.upperBound - 1)
			}
			guard !range.isEmpty else { continue }
			var text = String(decoding: source[range], as: UTF8.self)
			var name: String?
			var offset = range.lowerBound - inner.lowerBound
			if let label = text.range(of: #"^[A-Za-z_][A-Za-z0-9_]*:\s+"#, options: .regularExpression) {
				name = "$" + String(text[..<label.upperBound].prefix { $0 != ":" })
				offset += text.utf8.distance(from: text.startIndex, to: label.upperBound)
				text = String(text[label.upperBound...])
			}
			arguments.append(Argument(text: text, offset: offset..<(range.upperBound - inner.lowerBound), name: name, impure: false))
		}
		var site = Site(inner: Int32(inner.lowerBound)..<Int32(inner.upperBound),
		                text: String(decoding: source[inner], as: UTF8.self), arguments: arguments)
		site.neon = true
		return site
	}

	/// The class a service of a NEON file has, from the `factory`, `create`, `class` or `type` beside `setup`,
	/// from the service it `extends` or from the class a `decorator` is for. `key` is the token of `setup`.
	private static func neonOwner(of key: Int, _ lines: [(indent: Int, tokens: Range<Int>)], _ tokens: [NEONParser.Token],
	                              in source: [UInt8], returns: (String, String) -> String?,
	                              isInterface: (String) -> Bool) -> String? {
		func text(_ at: Int) -> String { String(decoding: source[tokens[at].range], as: UTF8.self) }
		func isKey(_ at: Int, _ names: [String]) -> Bool {
			at + 2 < tokens.count && tokens[at + 1].kind == .char(UInt8(ascii: ":")) && names.contains(text(at))
				&& tokens[at + 2].kind == .literal
		}
		// Services already looked up, nil while one is being resolved, so that references cannot circle.
		var services: [String: String?] = [:]
		func owner(at name: Int, depth: Int) -> String? {
			guard isKey(name, ["factory", "create", "class", "type"]) else { return nil }
			var written = text(name + 2)
			// `@name` is a service, `@Class\Name` a type, `Class::method` makes what the method returns.
			let service = written.hasPrefix("@") && !written.contains("\\")
			if written.hasPrefix("@") { written.removeFirst() }
			if written.hasPrefix("\\") { written.removeFirst() }
			let parts = written.components(separatedBy: "::")
			guard parts.count <= 2 else { return nil }
			let type = service ? serviceClass(parts[0], depth: depth + 1) : parts[0].lowercased()
			guard let type else { return nil }
			if parts.count == 2 { return returns(type, parts[1].lowercased()) }
			// An interface of a factory makes what its `create` returns.
			return isInterface(type) ? returns(type, "create") ?? type : type
		}
		func serviceClass(_ name: String, depth: Int) -> String? {
			if let known = services[name] { return known }
			guard depth <= 5 else { return nil }
			services.updateValue(nil, forKey: name)
			let found = service(named: name, depth: depth)
			services.updateValue(found, forKey: name)
			return found
		}
		/// The lines around `number` that are as deep as it is.
		func neighbours(_ number: Int) -> [Int] {
			let indent = lines[number].indent
			var up = number
			while up > 0, lines[up - 1].indent >= indent { up -= 1 }
			var down = number
			while down + 1 < lines.count, lines[down + 1].indent >= indent { down += 1 }
			return (up...down).filter { lines[$0].indent == indent }.map { lines[$0].tokens.lowerBound }
		}
		func ownerOf(keys: [Int], depth: Int) -> String? {
			for name in keys {
				if let found = owner(at: name, depth: depth) { return found }
				if isKey(name, ["extends"]), let found = serviceClass(text(name + 2), depth: depth + 1) { return found }
			}
			return nil
		}
		/// The class of the service of this name, written as `name: Class(…)` or with keys below.
		func service(named name: String, depth: Int) -> String? {
			guard let at = lines.firstIndex(where: {
				$0.tokens.count >= 2 && tokens[$0.tokens.lowerBound].kind == .literal && text($0.tokens.lowerBound) == name
					&& tokens[$0.tokens.lowerBound + 1].kind == .char(UInt8(ascii: ":"))
			}) else { return nil }
			let line = lines[at]
			if line.tokens.count > 2, tokens[line.tokens.lowerBound + 2].kind == .literal {
				let written = text(line.tokens.lowerBound + 2)
				return written.contains("\\") && !written.hasPrefix("@") && !written.contains("::")
					? written.drop { $0 == "\\" }.lowercased() : nil
			}
			guard at + 1 < lines.count, lines[at + 1].indent > line.indent else { return nil }
			return ownerOf(keys: neighbours(at + 1), depth: depth)
		}
		// Written in one line as `{factory: Class, setup: [...]}`: the keys of the same brackets.
		var depth = 0
		var at = key - 1
		while at >= 0, tokens[at].kind != .newline {
			if case .char(let c) = tokens[at].kind {
				if ")]}".utf8.contains(c) { depth += 1 }
				if "([{".utf8.contains(c) {
					if depth == 0 { break }
					depth -= 1
				}
				if depth == 0, c == UInt8(ascii: ","), at + 1 < tokens.count, let found = owner(at: at + 1, depth: 0) { return found }
			}
			at -= 1
		}
		if at >= 0, tokens[at].kind != .newline {
			for candidate in at + 1..<tokens.count where tokens[candidate].kind != .newline {
				if let found = owner(at: candidate, depth: 0) { return found }
			}
		}
		// Written in lines: the keys of the same indentation.
		guard let number = lines.firstIndex(where: { $0.tokens.contains(key) }) else { return nil }
		if let found = ownerOf(keys: neighbours(number), depth: 0) { return found }
		// A decorator is named by the class it is for.
		var top = number
		while top > 0, lines[top].indent > 0 { top -= 1 }
		guard text(lines[top].tokens.lowerBound) == "decorator",
		      let parent = (0..<number).last(where: { lines[$0].indent < lines[number].indent }),
		      tokens[lines[parent].tokens.lowerBound].kind == .literal,
		      lines[parent].tokens.count > 1, tokens[lines[parent].tokens.lowerBound + 1].kind == .char(UInt8(ascii: ":"))
		else { return nil }
		return text(lines[parent].tokens.lowerBound).drop { $0 == "\\" }.lowercased()
	}

	/// Calls written as `setup: - name(…)`. They belong to the class of their service. Without a known
	/// class they are the calls of the method when nothing else has its name (`guessed`).
	private static func neonSetup(_ tokens: [NEONParser.Token], in source: [UInt8], method: String, unique: Bool,
	                              returns: (String, String) -> String?, isInterface: (String) -> Bool,
	                              derives: (String) -> Bool) -> (sites: [Site], unclear: Int, resolved: Int, guessed: Int) {
		var lines: [(indent: Int, tokens: Range<Int>)] = []
		var start = 0
		func add(_ end: Int) {
			guard end > start else { return }
			var range = start..<end
			var indent = tokens[start].indent?.count ?? 0
			// `- key: value` is a mapping indented by the bullet.
			if tokens[start].kind == .char(UInt8(ascii: "-")), range.count > 1 {
				indent += tokens[start + 1].range.lowerBound - tokens[start].range.lowerBound
				range = (start + 1)..<end
			}
			lines.append((indent, range))
		}
		for (at, token) in tokens.enumerated() where token.kind == .newline {
			add(at)
			start = at + 1
		}
		add(tokens.count)
		var result: (sites: [Site], unclear: Int, resolved: Int, guessed: Int) = ([], 0, 0, 0)
		for (number, line) in lines.enumerated() {
			// The key may also stand inside braces of the line.
			for key in line.tokens where tokens[key].kind == .literal && key + 1 < tokens.count
				&& tokens[key + 1].kind == .char(UInt8(ascii: ":"))
				&& String(decoding: source[tokens[key].range], as: UTF8.self) == "setup" {
				var region = Array((key + 2)..<line.tokens.upperBound)
				var next = number + 1
				while next < lines.count, lines[next].indent > line.indent {
					region += Array(lines[next].tokens)
					next += 1
				}
				let owner = neonOwner(of: key, lines, tokens, in: source, returns: returns, isInterface: isInterface)
				for at in region where tokens[at].kind == .literal && at + 1 < tokens.count {
					guard String(decoding: source[tokens[at].range], as: UTF8.self).lowercased() == method,
					      tokens[at + 1].kind == .char(UInt8(ascii: "(")), tokens[at + 1].range.lowerBound == tokens[at].range.upperBound,
					      at > 0, case .char(let before) = tokens[at - 1].kind,
					      [UInt8(ascii: "-"), UInt8(ascii: "["), UInt8(ascii: ",")].contains(before)
					else { continue }
					if let owner {
						result.resolved += 1
						guard derives(owner) else { continue }
					} else if unique {
						result.resolved += 1
						result.guessed += 1
					} else {
						result.unclear += 1
						continue
					}
					if let site = neonCall(tokens, at: at, in: source) { result.sites.append(site) } else { result.unclear += 1 }
				}
			}
		}
		return result
	}

	/// The calls of a NEON file written as `Class(…)` or `Class::method(…)`. `unclear` counts the ones left alone.
	static func neonSites(in source: [UInt8], constructor: String?, method: String?,
	                      classes: Set<String>, unique: Bool, returns: (String, String) -> String?, isInterface: (String) -> Bool,
	                      derives: (String) -> Bool) -> (sites: [Site], unclear: Int, resolved: Int, guessed: Int) {
		let tokens = NEONParser.tokens(of: source)
		var sites: [Site] = []
		var unclear = 0
		var resolved = 0
		var guessed = 0
		for reference in NEONNames(source: source).references where !reference.inParameters && !reference.quoted {
			let lowered = reference.type.lowercased()
			let hit = constructor != nil ? reference.member == nil && classes.contains(lowered)
				: method.map { reference.member?.lowercased() == $0 && classes.contains(lowered) } ?? false
			guard hit, let at = tokens.firstIndex(where: {
				$0.range.lowerBound <= reference.range.lowerBound && reference.range.upperBound <= $0.range.upperBound
			}), at + 1 < tokens.count, tokens[at + 1].kind == .char(UInt8(ascii: "(")),
			tokens[at + 1].range.lowerBound == tokens[at].range.upperBound else { continue }
			guard let site = neonCall(tokens, at: at, in: source) else {
				unclear += 1
				continue
			}
			sites.append(site)
		}
		if let method {
			let setup = neonSetup(tokens, in: source, method: method, unique: unique, returns: returns, isInterface: isInterface,
			                      derives: derives)
			guessed += setup.guessed
			sites += setup.sites
			unclear += setup.unclear
			resolved += setup.resolved
		}
		return (sites, unclear, resolved, guessed)
	}

	/// Whether a `__call` of the index does something with the name or the arguments besides passing them on.
	private static func hasOpaqueMagicCall(index: PHPIndex, allowingSmartObject: Bool, read: (String) -> [UInt8]?) -> Bool {
		index.magicCalls().contains { entry in
			if entry.type.name.lowercased() == "nette\\smartobject" { return !allowingSmartObject }
			return !passesOn(entry.member, in: entry.path, read: read)
		}
	}

	/// A `__call` that only uses its name as the method to call (`->$name(`, `[$object, $name]`) or in an error,
	/// and passes the arguments on or ignores both.
	private static func passesOn(_ member: PHPSymbol, in path: String, read: (String) -> [UInt8]?) -> Bool {
		guard let source = read(path), Int(member.range.upperBound) <= source.count else { return false }
		let declaration = source[Int(member.range.lowerBound)..<Int(member.range.upperBound)]
		let tree = PHPParser.parse(Array("<?php class X {\n".utf8) + declaration + Array("\n}".utf8))
		guard let method = tree.nodes.indices.first(where: { tree.nodes[$0].kind == .method }),
		      let list = tree.child(method, .parameterList) else { return false }
		let parameters = tree.children(of: list, .parameter).compactMap { tree.child($0, .variable) }.map { tree.text(of: $0) }
		guard parameters.count >= 2 else { return parameters.isEmpty }
		var usesName = false, usesArguments = false
		let arrow: Set<UInt8> = [PHPOp.arrow, PHPOp.nullsafe, PHPOp.doubleColon]
		for at in Int(tree.nodes[list].endToken)..<Int(tree.nodes[method].endToken) where tree.tokens[at].kind == .variable {
			let written = tree.text(of: tree.tokens[at])
			if written == parameters[1] { usesArguments = true }
			guard written == parameters[0] else { continue }
			usesName = true
			let before = tree.significant(before: at).map { tree.tokens[$0] }
			let after = tree.significant(after: at).map { tree.tokens[$0] }
			let isCall = before.map { $0.kind == .op && arrow.contains($0.op) } == true && after?.op == UInt8(ascii: "(")
			let isCallable = before?.op == UInt8(ascii: ",") && after?.op == UInt8(ascii: "]")
			if !isCall, !isCallable, !tree.isInThrow(at) { return false }
		}
		return usesName || !usesArguments
	}

	/// `parts` in the layout of the `text` they replace: one per line when it was.
	static func layout(_ parts: [String], replacing text: String) -> String {
		let isBlank: (Character) -> Bool = { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }
		guard !parts.isEmpty else { return "" }
		guard text.prefix(while: isBlank).contains("\n") else { return parts.joined(separator: ", ") }
		let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
		let indent = lines.count > 1 ? String(lines[1].prefix { $0 == " " || $0 == "\t" }) : ""
		let closing = lines.last.map { $0.allSatisfy(isBlank) ? "\n" + $0.filter { $0 == " " || $0 == "\t" } : "" } ?? ""
		let comma = text.last(where: { !isBlank($0) }) == "," ? "," : ""
		return "\n" + indent + parts.joined(separator: ",\n" + indent) + comma + closing
	}
}

nonisolated extension PHPSyntaxTree {
	/// Whether the statement of the token starts with `throw`.
	func isInThrow(_ token: Int) -> Bool {
		var at = token - 1
		let ends = [UInt8(ascii: ";"), UInt8(ascii: "{"), UInt8(ascii: "}")]
		while at >= 0, !(tokens[at].kind == .op && ends.contains(tokens[at].op)) { at -= 1 }
		return significant(after: at).map { isWord($0, "throw") } ?? false
	}

	/// The next token that is not whitespace or a comment.
	func significant(after token: Int) -> Int? {
		tokens.indices.dropFirst(token + 1).first { !tokens[$0].isTrivia }
	}

	func significant(before token: Int) -> Int? {
		tokens.indices.prefix(token).last { !tokens[$0].isTrivia }
	}

	func isWord(_ token: Int, _ word: String) -> Bool {
		tokens[token].kind == .ident && text(of: tokens[token]).lowercased() == word
	}

	/// Token index of every token by where it ends.
	var tokenEnds: [Int32: Int] {
		var result: [Int32: Int] = [:]
		for (i, token) in tokens.enumerated() where PHPUsages.named.contains(token.kind) { result[token.end] = i }
		return result
	}

	/// Argument lists by the token of their opening bracket.
	var argumentLists: [Int: Int] {
		var result: [Int: Int] = [:]
		for node in nodes.indices where nodes[node].kind == .argumentList { result[Int(nodes[node].firstToken)] = node }
		return result
	}

	/// Token ranges of `use` declarations.
	var importedRanges: [Range<Int32>] {
		nodes.filter { $0.kind == .useDeclaration }.map { $0.firstToken..<$0.endToken }
	}

	/// Whether the token is the name in a declaration of a function, method, class or constant.
	func isDeclarationName(_ token: Int) -> Bool {
		guard let before = significant(before: token), tokens[before].kind == .ident else { return false }
		return ["function", "class", "interface", "trait", "enum", "const"].contains(text(of: tokens[before]).lowercased())
	}

	/// The function and method nodes that declare one of `targets` in `file`.
	func declarations(of targets: Set<PHPUsages.Target>, in file: String) -> [Int] {
		nodes.indices.filter { node in
			guard nodes[node].kind == .function || nodes[node].kind == .method,
			      let list = child(node, .parameterList), let name = significant(before: Int(nodes[list].firstToken))
			else { return false }
			return targets.contains(.init(path: file, start: tokens[name].start))
		}
	}

	/// `new self(` and `new static(`, which are not followed.
	var dynamicNew: Int {
		var count = 0
		for i in tokens.indices where isWord(i, "new") {
			guard let word = significant(after: i), isWord(word, "self") || isWord(word, "static"),
			      let open = significant(after: word), tokens[open].kind == .op, tokens[open].op == UInt8(ascii: "(")
			else { continue }
			count += 1
		}
		return count
	}

	/// The text between the brackets of an argument or parameter list.
	func site(of list: Int, arguments: [PHPChangeSignature.Argument]?) -> PHPChangeSignature.Site? {
		let node = nodes[list]
		let open = tokens[Int(node.firstToken)], close = tokens[Int(node.endToken) - 1]
		guard node.endToken - node.firstToken >= 2, open.op == UInt8(ascii: "("), close.op == UInt8(ascii: ")")
		else { return nil }
		let inner = open.end..<close.start
		let text = String(decoding: source[Int(inner.lowerBound)..<Int(inner.upperBound)], as: UTF8.self)
		var site = PHPChangeSignature.Site(inner: inner, text: text, arguments: arguments)
		let covered = children(of: list).map { nodes[$0].firstToken..<nodes[$0].endToken }
		site.hasComments = (Int(node.firstToken) + 1..<Int(node.endToken) - 1).contains { at in
			(tokens[at].kind == .comment || tokens[at].kind == .docComment) && !covered.contains { $0.contains(Int32(at)) }
		}
		return site
	}

	/// The arguments, nil when one is unpacked or a first-class callable.
	func arguments(of list: Int) -> [PHPChangeSignature.Argument]? {
		var result: [PHPChangeSignature.Argument] = []
		let open = Int(tokens[Int(nodes[list].firstToken)].end)
		func offset(_ node: Int) -> Range<Int> {
			Int(tokens[Int(nodes[node].firstToken)].start) - open..<Int(tokens[Int(nodes[node].endToken) - 1].end) - open
		}
		for part in children(of: list) {
			guard nodes[part].kind == .argument else {
				result.append(.init(text: text(of: part), offset: offset(part), name: nil, impure: isImpure(part)))
				continue
			}
			let inner = children(of: part)
			guard !nodes[part].modifiers.contains(.variadic), inner.count == 2 else { return nil }
			result.append(.init(text: text(of: inner[1]), offset: offset(inner[1]), name: "$" + text(of: inner[0]),
			                    impure: isImpure(inner[1])))
		}
		return result
	}

	/// Whether the declaration asks for all its arguments, the ones it does not declare too.
	func readsArguments(in node: Int) -> Bool {
		let first = Int(nodes[node].firstToken), last = Int(nodes[node].endToken)
		return tokens[first..<last].contains {
			$0.kind == .ident && ["func_get_args", "func_get_arg", "func_num_args"].contains(text(of: $0).lowercased())
		}
	}

	/// Whether the expression calls, creates, assigns, steps or throws.
	func isImpure(_ node: Int) -> Bool {
		var stack = [node]
		let kinds: Set<PHPNodeKind> = [.call, .methodCall, .staticCall, .newExpression, .assignment, .postfix, .yieldExpression,
		                               .throwExpression, .cloneExpression, .anonymousClass]
		while let next = stack.popLast() {
			if kinds.contains(nodes[next].kind) { return true }
			if nodes[next].kind == .unary {
				let first = tokens[Int(nodes[next].firstToken)]
				if first.kind == .op, text(of: first) == "++" || text(of: first) == "--" { return true }
			}
			if nodes[next].kind != .closure, nodes[next].kind != .arrowFunction { stack.append(contentsOf: children(of: next)) }
		}
		return false
	}

	/// The doc comment right before a declaration.
	func doc(before node: Int) -> (range: Range<Int32>, text: String)? {
		var at = Int(nodes[node].firstToken) - 1
		while at >= 0, tokens[at].kind == .whitespace { at -= 1 }
		guard at >= 0, tokens[at].kind == .docComment else { return nil }
		let range = tokens[at].start..<tokens[at].end
		return (range, text(of: tokens[at]))
	}

	/// Variables written in `node` outside of `list`.
	func variables(in node: Int, except list: Int) -> Set<String> {
		var result: Set<String> = []
		var stack = children(of: node).filter { $0 != list }
		while let next = stack.popLast() {
			if nodes[next].kind == .variable { result.insert(text(of: next)) }
			stack.append(contentsOf: children(of: next))
		}
		return result
	}
}

nonisolated private extension PHPDefinition {
	/// The function or method whose name or parameters are at `offset`.
	func header(at offset: Int, path: String) -> [PHPIndex.Declaration] {
		var best: (name: Int, size: Int32)?
		for node in tree.nodes.indices where tree.nodes[node].kind == .function || tree.nodes[node].kind == .method {
			guard let list = tree.child(node, .parameterList), let name = tree.significant(before: Int(tree.nodes[list].firstToken))
			else { continue }
			let start = Int(tree.tokens[name].start)
			let end = Int(tree.tokens[Int(tree.nodes[list].endToken) - 1].end)
			guard start <= offset, offset <= end else { continue }
			if Int32(end - start) < best?.size ?? .max { best = (name, Int32(end - start)) }
		}
		guard let best else { return [] }
		let start = tree.tokens[best.name].start
		return members(of: PHPSymbolCollector.symbols(in: tree)).filter { $0.nameRange.lowerBound == start }
			.map { .init(path: path, symbol: $0) }
	}

	private func members(of symbols: [PHPSymbol]) -> [PHPSymbol] {
		symbols.flatMap { [$0] + $0.members }.filter { $0.kind == .function || $0.kind == .method }
	}

	/// The type that declares a member.
	func owner(of member: PHPIndex.Declaration) -> PHPIndex.Declaration? {
		let symbols = path == member.path ? parsed[path] : index.symbols(in: member.path)
		return (symbols ?? []).first { $0.members.contains { $0.nameRange == member.symbol.nameRange } }
			.map { .init(path: member.path, symbol: $0) }
	}
}
