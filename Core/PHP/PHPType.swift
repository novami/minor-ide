/// What a value may be: any of its parts. `static` stands for the class a member is used on.
nonisolated public struct PHPType: Equatable, Sendable {
	public struct Part: Equatable, Sendable {
		public enum Kind: UInt8, Sendable {
			/// `Foo<Bar>`, also `object{…}` with an empty name.
			case named
			/// An array or `iterable`: its last argument is the value.
			case array
			/// `class-string<Foo>`.
			case classString
			/// `callable(A, B): C`, the arguments are A, B and C.
			case callable
			/// A template of the class or function around, see `PHPGenerics`.
			case template
		}

		public var kind = Kind.named
		public var name = ""
		public var arguments: [PHPType] = []
		/// The known keys of an array or properties of an object.
		public var fields: [Field] = []
		/// Where a row or a selection of `Nette\Database` is from.
		var rows: PHPRowSource?
	}

	public struct Field: Equatable, Sendable {
		public var name: String
		public var type: PHPType
	}

	/// Code whose types grow with every use stops here.
	private static let maxParts = 32
	private static let maxNesting = 8
	static let maxFields = 200

	public var parts: [Part] = []

	init(parts: [Part] = []) { self.parts = parts }

	init(classes: [String]) { parts = classes.map { Part(name: $0) } }

	/// An array of the values.
	init(element: PHPType) { parts = [Part(kind: .array, arguments: element.isEmpty ? [] : [element])] }

	public var isEmpty: Bool { parts.isEmpty }

	/// The classes the value may be an instance of.
	public var classes: [String] {
		Self.unique(parts.compactMap { $0.kind == .named && !$0.name.isEmpty ? $0.name : nil })
	}

	/// The classes when nothing depends on how the code is used.
	var certainClasses: [String] { parts.contains { $0.kind == .template } ? [] : classes }

	static let builtin: Set<String> = [
		"array", "bool", "boolean", "callable", "double", "false", "float", "int", "integer", "iterable", "list", "mixed",
		"never", "null", "numeric", "object", "resource", "scalar", "string", "true", "void",
	]
	private static let arrays: Set<String> = [
		"array", "iterable", "list", "non-empty-array", "non-empty-list", "associative-array", "callable-array",
	]
	private static let classStrings: Set<String> = ["class-string", "interface-string", "enum-string", "trait-string"]

	/// What the code says, refined by what the doc comment adds.
	func refined(by documented: PHPType) -> PHPType {
		// `Selection|User[]` and `array` with `User[]`: the array only says what is inside.
		if documented.parts.contains(where: { $0.kind != .array }) { return documented }
		var result = PHPType(parts: parts.filter { $0.kind != .array || documented.isEmpty })
		result.add(documented)
		return result
	}

	mutating func add(_ other: PHPType) {
		for part in other.parts where parts.count < Self.maxParts && !parts.contains(part) { parts.append(part) }
	}

	/// The names in order, each once.
	static func unique(_ names: [String]) -> [String] {
		var seen: Set<String> = []
		return names.filter { seen.insert($0).inserted }
	}

	/// The key or property, nil when it is not known.
	func field(_ name: String) -> PHPType? {
		var result: PHPType?
		for part in parts {
			guard let field = part.fields.first(where: { $0.name == name }) else { continue }
			if result?.add(field.type) == nil { result = field.type }
		}
		return result
	}

	/// The same type with every part replaced.
	private func mapped(depth: Int = 0, _ replace: (Part) -> [Part]?) -> PHPType {
		guard depth < Self.maxNesting else { return PHPType() }
		var result = PHPType()
		for part in parts {
			if let replaced = replace(part) {
				result.add(PHPType(parts: replaced))
				continue
			}
			var copy = part
			if !part.arguments.isEmpty { copy.arguments = part.arguments.map { $0.mapped(depth: depth + 1, replace) } }
			if !part.fields.isEmpty { copy.fields = part.fields.map { Field(name: $0.name, type: $0.type.mapped(depth: depth + 1, replace)) } }
			result.add(PHPType(parts: [copy]))
		}
		return result
	}

	/// Templates replaced by what they stand for, `static` by the class a member is reached through.
	func replacing(_ templates: [String: PHPType], owner: [Part]? = nil) -> PHPType {
		guard needsReplacing else { return self }
		return mapped { part in
			switch part.kind {
			case .template: templates[part.name]?.parts
			case .named where part.name == "static":
				// `static<T>` says more than the class it was reached through, when that is not generic.
				owner?.map { own in
					var own = own
					if own.arguments.isEmpty { own.arguments = part.arguments.map { $0.replacing(templates, owner: owner) } }
					return own
				}
			default: nil
			}
		}
	}

	private var needsReplacing: Bool {
		parts.contains { part in
			part.kind == .template || part.kind == .named && part.name == "static"
				|| part.arguments.contains(where: \.needsReplacing) || part.fields.contains { $0.type.needsReplacing }
		}
	}

	var hasTemplates: Bool {
		parts.contains { part in
			part.kind == .template || part.arguments.contains(where: \.hasTemplates) || part.fields.contains { $0.type.hasTemplates }
		}
	}

	/// Without what is not known: a template says nothing by itself.
	var withoutTemplates: PHPType {
		hasTemplates ? mapped { $0.kind == .template ? [] : nil } : self
	}

	/// What an instance of the named class is, for `class-string`.
	var namedClasses: PHPType {
		var result = PHPType()
		for part in parts where part.kind == .classString { part.arguments.first.map { result.add($0) } }
		return result
	}

	private static let rows: Set<String> = [
		"nette\\database\\resultset", "nette\\database\\row", "nette\\database\\table\\activerow", "nette\\database\\table\\groupedselection", "nette\\database\\table\\selection",
	]

	/// Whether the type holds a row or a selection of a database table.
	var hasRows: Bool {
		parts.contains { Self.rows.contains($0.name.lowercased()) || $0.arguments.contains(where: \.hasRows) }
	}

	/// The tables of the rows and selections.
	var tables: [String] { Self.unique(parts.flatMap { $0.rows?.tables ?? [] }) }

	/// Rows and selections that are not known to be from elsewhere are from here.
	func from(_ rows: PHPRowSource?) -> PHPType {
		guard let rows, hasRows else { return self }
		var result = self
		for i in result.parts.indices {
			if Self.rows.contains(result.parts[i].name.lowercased()), result.parts[i].rows == nil { result.parts[i].rows = rows }
			result.parts[i].arguments = result.parts[i].arguments.map { $0.from(rows) }
		}
		return result
	}

	/// The signatures of callbacks in the type.
	var callables: [Part] { parts.filter { $0.kind == .callable } }

	/// Written names made fully qualified. Built-in ones are dropped. `owner` is the surrounding type,
	/// `names` are the templates and aliases that hide classes.
	func resolved(in scope: PHPNameScope, owner: PHPSymbol?, names: [String: PHPType] = [:]) -> PHPType {
		func inner(_ types: [PHPType]) -> [PHPType] { types.map { $0.resolved(in: scope, owner: owner, names: names) } }
		var result = PHPType()
		for part in parts {
			var copy = part
			copy.fields = part.fields.map { Field(name: $0.name, type: $0.type.resolved(in: scope, owner: owner, names: names)) }
			let lower = part.name.lowercased()
			if part.kind == .array || part.kind == .named && Self.arrays.contains(lower) {
				// `array<string>` says as little as `array`.
				let value = part.arguments.last.map { inner([$0]) }?.filter { !$0.isEmpty } ?? []
				copy = Part(kind: .array, arguments: value, fields: copy.fields)
				result.add(PHPType(parts: [copy]))
			} else if part.kind == .callable {
				copy.arguments = inner(part.arguments)
				result.add(PHPType(parts: [copy]))
			} else if let known = names[part.name] {
				result.add(known)
			} else if Self.classStrings.contains(lower) {
				if let named = inner(part.arguments).last, !named.isEmpty { result.add(PHPType(parts: [Part(kind: .classString, arguments: [named])])) }
			} else if lower == "object" || lower == "stdclass" || lower == "\\stdclass", !copy.fields.isEmpty {
				copy.name = "stdClass"
				result.add(PHPType(parts: [copy]))
			} else {
				copy.arguments = inner(part.arguments)
				for name in Self.resolved(part.name, in: scope, owner: owner) {
					copy.name = name
					result.add(PHPType(parts: [copy]))
				}
			}
		}
		return result
	}

	private static func resolved(_ name: String, in scope: PHPNameScope, owner: PHPSymbol?) -> [String] {
		let lower = name.lowercased()
		switch lower {
		case "static", "$this": return ["static"]
		// In a trait `self` is whoever uses it.
		case "self":
			guard let owner, owner.kind != .traitType, !owner.name.isEmpty else { return ["static"] }
			return [owner.name]
		case "parent": return owner?.extends ?? []
		default:
			// Pseudo types like `literal-string` contain a dash.
			if builtin.contains(lower) || lower.contains("-") || lower.hasPrefix("$") || name.isEmpty { return [] }
			return [scope.resolveClass(name)]
		}
	}

	/// The type as a doc comment writes it, nil when it names no class.
	func text(static owner: String) -> String? {
		func argument(_ type: PHPType) -> String { type.text(static: owner) ?? "mixed" }
		func list(_ fields: [Field]) -> String {
			"{" + fields.map { "'" + $0.name.replacingOccurrences(of: "'", with: "") + "': " + argument($0.type) }.joined(separator: ", ") + "}"
		}
		let texts = parts.compactMap { part -> String? in
			let inner = part.arguments.isEmpty ? "" : "<" + part.arguments.map(argument).joined(separator: ", ") + ">"
			switch part.kind {
			case .named:
				if !part.fields.isEmpty { return "object" + list(part.fields) }
				return part.name.isEmpty ? nil : "\\" + (part.name == "static" ? owner : part.name) + inner
			case .array:
				if !part.fields.isEmpty { return "array" + list(part.fields) }
				return inner.isEmpty ? nil : "array" + inner
			case .classString: return "class-string" + inner
			case .callable, .template: return nil
			}
		}
		return texts.isEmpty ? nil : texts.joined(separator: "|")
	}
}

/// What doc comments say about a class, function or method that depends on how it is used.
nonisolated public final class PHPGenerics: Equatable, Sendable {
	/// `@template Name of Bound`.
	struct Template: Equatable, Sendable {
		/// Unique within the class and its methods: the name, for functions and methods with `()`.
		var key: String
		var bound: PHPType
	}

	/// A parameter whose type depends on a template, or that takes a callback with a known signature.
	struct Parameter: Equatable, Sendable {
		var name: String
		var position: Int
		var isVariadic: Bool
		var type: PHPType
	}

	let templates: [Template]
	let parameters: [Parameter]
	/// `@extends`, `@implements` and `@use` with their arguments.
	let ancestors: [PHPType.Part]

	init?(templates: [Template] = [], parameters: [Parameter] = [], ancestors: [PHPType.Part] = []) {
		if templates.isEmpty, parameters.isEmpty, ancestors.isEmpty { return nil }
		self.templates = templates
		self.parameters = parameters
		self.ancestors = ancestors
	}

	/// What the templates are at least.
	var bounds: [String: PHPType] {
		Dictionary(templates.map { ($0.key, $0.bound) }) { first, _ in first }
	}

	/// The arguments written after the name of a class, a template without one is its bound.
	func assign(_ arguments: [PHPType]) -> [String: PHPType] {
		var result = bounds
		// `Collection<User>` of a class with a key and a value names the value.
		let skipped = arguments.count == 1 && templates.count > 1 && ["TKey", "K", "Key"].contains(templates[0].key) ? 1 : 0
		for (template, argument) in zip(templates.dropFirst(skipped), arguments) where !argument.isEmpty { result[template.key] = argument }
		return result
	}

	public static func == (one: PHPGenerics, other: PHPGenerics) -> Bool {
		one === other || one.templates == other.templates && one.parameters == other.parameters && one.ancestors == other.ancestors
	}

	/// Templates and aliases a doc comment declares, for `PHPType.resolved`.
	static func names(in documentation: PHPDocComment?, suffix: String, scope: PHPNameScope, owner: PHPSymbol?,
	                  outer: [String: PHPType] = [:]) -> (names: [String: PHPType], templates: [Template]) {
		guard let documentation, !documentation.templates.isEmpty || !documentation.aliases.isEmpty else { return (outer, []) }
		var names = outer, templates: [Template] = []
		for template in documentation.templates {
			names[template.name] = PHPType(parts: [.init(kind: .template, name: template.name + suffix)])
		}
		for template in documentation.templates {
			let bound = template.bound.resolved(in: scope, owner: owner, names: names).withoutTemplates
			templates.append(Template(key: template.name + suffix, bound: bound))
		}
		for alias in documentation.aliases { names[alias.name] = alias.type.resolved(in: scope, owner: owner, names: names) }
		return (names, templates)
	}
}

/// The typed tags of one doc comment, with names as written.
nonisolated struct PHPDocComment {
	struct Member {
		var name: String
		var type: PHPType
		var isStatic = false
		/// Byte offset of the name inside the comment.
		var offset: Int
	}

	/// `@var`. The name is nil when the tag has none.
	var variables: [(name: String?, type: PHPType)] = []
	/// `@param`, by name without `$`.
	var parameters: [String: PHPType] = [:]
	var returns: PHPType?
	var templates: [(name: String, bound: PHPType)] = []
	/// `@phpstan-type Name array{…}`.
	var aliases: [(name: String, type: PHPType)] = []
	/// `@extends`, `@implements` and `@use`.
	var ancestors: [PHPType.Part] = []
	var properties: [Member] = []
	var methods: [Member] = []

	/// A name with its byte offset inside the comment.
	struct Place {
		let name: String
		let offset: Int
	}

	/// `Foo::bar()`, `Foo::$bar` or `Foo::BAR`, also `bar()` of the class around.
	struct Reference {
		enum Kind { case method, property, constant }

		/// The class as written, nil for the one around.
		let owner: String?
		let name: Place
		let kind: Kind
	}

	/// Where the names of types and the `$name` of `@param` stand, only with `records`.
	private(set) var places: (types: [Place], parameters: [Place]) = ([], [])
	/// The members named in tags, only with `records`.
	private(set) var references: [Reference] = []
	private let records: Bool

	/// What a tag of an analyzer says goes before the plain one.
	private var exact: Set<String> = []

	init(_ text: String, records: Bool = false) {
		self.records = records
		let bytes = Array(text.utf8)
		var start = 0
		while start < bytes.count {
			let end = bytes[start...].firstIndex(of: 0x0A) ?? bytes.count
			if bytes[start..<end].contains(UInt8(ascii: "@")) {
				let end = Self.end(of: start..<end, in: bytes)
				read(Line(bytes: bytes, position: start, end: end, records: records))
				// `@param A $a @return B` on one line.
				for at in start..<end where bytes[at] == UInt8(ascii: "@") && at > start && bytes[at - 1] == 0x20 {
					if bytes[start..<at].contains(UInt8(ascii: "@")) { read(Line(bytes: bytes, position: at, end: end, records: records)) }
				}
				// `{@see Foo::bar()}` within a text.
				if records {
					for at in start..<end where bytes[at] == UInt8(ascii: "@") && at > start && bytes[at - 1] == UInt8(ascii: "{") {
						read(Line(bytes: bytes, position: at, end: end, records: true))
					}
				}
			}
			start = end + 1
		}
	}

	/// The end of a tag whose brackets close on one of the next lines, else the end of its line.
	private static func end(of line: Range<Int>, in bytes: [UInt8]) -> Int {
		var depth = 0, i = line.lowerBound
		while i < bytes.count {
			switch bytes[i] {
			case UInt8(ascii: "{"), UInt8(ascii: "<"), UInt8(ascii: "("): depth += 1
			case UInt8(ascii: "}"), UInt8(ascii: ">"), UInt8(ascii: ")"): depth -= 1
			// The brackets of a description, not of a type.
			case UInt8(ascii: "@") where i > line.upperBound: return line.upperBound
			case 0x0A: if depth <= 0 { return i }
			default: break
			}
			i += 1
		}
		return line.upperBound
	}

	/// The type of `$name` that a `@var` tag gives, a tag without a name counts when `unnamed`.
	func variable(_ name: String, unnamed: Bool) -> PHPType? {
		variables.first { $0.name == name }?.type ?? (unnamed ? variables.first { $0.name == nil }?.type : nil)
	}

	private mutating func read(_ start: Line) {
		var line = start
		defer {
			places.types += line.types
			references += line.references
		}
		line.skip { $0 == 0x20 || $0 == 0x09 || $0 == UInt8(ascii: "*") || $0 == UInt8(ascii: "/") }
		guard line.eat("@") else { return }
		var tag = line.word()
		line.spaces()
		let prefix = ["phpstan-", "psalm-", "phan-"].first { tag.hasPrefix($0) }
		if let prefix { tag.removeFirst(prefix.count) }
		/// Whether this tag counts: one for an analyzer is not overwritten by a plain one.
		func counts(_ key: String) -> Bool {
			if prefix != nil { exact.insert(key) }
			return prefix != nil || !exact.contains(key)
		}
		switch tag {
		case "var":
			let type = line.type()
			let name = line.variable()?.name
			guard counts("$" + (name ?? "")) else { return }
			if prefix != nil { variables.removeAll { $0.name == name } }
			variables.append((name, type))
		case "param":
			let type = line.type()
			guard let variable = line.variable() else { return }
			if records { places.parameters.append(Place(name: variable.name, offset: variable.offset)) }
			if counts(variable.name) { parameters[variable.name] = type }
		case "return":
			let type = line.type()
			if counts("return") { returns = type }
		case "template", "template-covariant", "template-contravariant":
			let name = line.word()
			guard !name.isEmpty, !templates.contains(where: { $0.name == name }) else { return }
			line.spaces()
			let isBound = ["of", "as"].contains(line.word())
			line.spaces()
			templates.append((name, isBound ? line.type() : PHPType()))
		case "type":
			let name = line.word()
			line.spaces()
			if line.eat("=") { line.spaces() }
			if !name.isEmpty { aliases.append((name, line.type())) }
		case "extends", "implements", "use", "template-extends", "template-implements", "template-use":
			ancestors += line.type().parts.filter { $0.kind == .named && !$0.arguments.isEmpty }
		case "property", "property-read", "property-write":
			let type = line.type()
			if let variable = line.variable() {
				properties.append(Member(name: variable.name, type: type, offset: variable.offset))
			}
		case "method":
			var isStatic = false
			var before = line
			if before.word() == "static" {
				before.spaces()
				// `static name()` is static, `static foo()` may also be static with a return type.
				if before.peek != UInt8(ascii: "(") {
					isStatic = true
					line = before
				}
			}
			var type = PHPType()
			var named = line
			let offset = named.position
			var name = named.word()
			if named.peek != UInt8(ascii: "(") {
				type = line.type()
				line.spaces()
				named = line
				name = named.word()
				guard !name.isEmpty, !name.contains("$"), named.peek == UInt8(ascii: "(") else { return }
				methods.append(Member(name: name, type: type, isStatic: isStatic, offset: line.position))
				(line.position, named) = (named.position, line)
			} else if !name.isEmpty, !name.contains("$") {
				methods.append(Member(name: name, type: type, isStatic: isStatic, offset: offset))
				line.position = named.position
			}
			if records, line.peek == UInt8(ascii: "(") { _ = line.signature(depth: 0) }
		case "throws", "mixin", "coversDefaultClass":
			if records { _ = line.type() }
		case "see", "uses", "used-by", "covers", "link":
			if records { line.reference() }
		case "dataProvider", "depends":
			if records { line.reference(isMethod: true) }
		default:
			break
		}
	}

	/// A reader of one line of the comment.
	private struct Line {
		private static let maxDepth = 16

		let bytes: [UInt8]
		var position: Int
		let end: Int
		let records: Bool
		var types: [Place] = []
		var references: [Reference] = []

		var peek: UInt8 { position < end ? bytes[position] : 0 }

		mutating func skip(_ matches: (UInt8) -> Bool) {
			while position < end, matches(bytes[position]) { position += 1 }
		}

		/// Also to the next line, where the comment goes on after a `*`.
		mutating func spaces() {
			while true {
				skip { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }
				guard peek == 0x0A else { return }
				position += 1
				skip { $0 == 0x20 || $0 == 0x09 }
				_ = eat("*")
			}
		}

		mutating func eat(_ character: Character) -> Bool {
			guard peek == character.asciiValue else { return false }
			position += 1
			return true
		}

		/// Names, `$this` and tags like `property-read`.
		mutating func word() -> String {
			let start = position
			skip { PHPCompletion.isWord($0) || $0 == UInt8(ascii: "\\") || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "$") }
			return String(decoding: bytes[start..<position], as: UTF8.self)
		}

		/// `$name` next, also after `&` or `...`. The offset is that of the name.
		mutating func variable() -> (name: String, offset: Int)? {
			spaces()
			skip { $0 == UInt8(ascii: "&") || $0 == UInt8(ascii: ".") }
			guard eat("$") else { return nil }
			let offset = position
			let name = word()
			return name.isEmpty ? nil : (name, offset)
		}

		mutating func type(depth: Int = 0) -> PHPType {
			var result = atom(depth: depth)
			while true {
				var next = self
				next.spaces()
				guard next.eat("|") || next.eat("&") else { return result }
				next.spaces()
				// `Foo &$name` is a parameter passed by reference.
				if next.peek == UInt8(ascii: "$") && !next.startsThis || next.peek == UInt8(ascii: ".") { return result }
				self = next
				result.add(atom(depth: depth))
			}
		}

		private var startsThis: Bool {
			var copy = self
			return copy.word() == "$this"
		}

		private mutating func atom(depth: Int) -> PHPType {
			guard depth < Self.maxDepth else { return PHPType() }
			_ = eat("?")
			var result = PHPType()
			if peek == UInt8(ascii: "'") || peek == UInt8(ascii: "\"") {
				// A literal string.
				_ = quoted()
			} else if eat("(") {
				spaces()
				result = conditional(depth: depth) ?? type(depth: depth + 1)
				spaces()
				_ = eat(")")
			} else {
				let name = word()
				guard !name.isEmpty else { return result }
				if records { types.append(Place(name: name, offset: position - name.utf8.count)) }
				if peek == UInt8(ascii: ":"), position + 1 < end, bytes[position + 1] == UInt8(ascii: ":") {
					// `Foo::BAR` and `Foo::*` are values.
					if records { member(of: name) }
					skip { PHPCompletion.isWord($0) || $0 == UInt8(ascii: ":") || $0 == UInt8(ascii: "*") }
					return result
				}
				var part = PHPType.Part(name: name)
				if eat("<") { part.arguments = arguments(depth: depth) }
				if peek == UInt8(ascii: "{") { part.fields = fields(depth: depth) }
				let lower = name.lowercased()
				if peek == UInt8(ascii: "("), ["callable", "closure", "\\closure", "pure-callable", "pure-closure"].contains(lower) {
					let signature = signature(depth: depth)
					if lower.hasSuffix("closure") { result.parts.append(part) }
					part = PHPType.Part(kind: .callable, arguments: signature)
				}
				result.parts.append(part)
			}
			while eat("[") {
				_ = eat("]")
				result = PHPType(element: result)
			}
			return result
		}

		/// What `@see` names: a class, a member, or a method of the class around.
		mutating func reference(isMethod: Bool = false) {
			var next = self
			let name = next.word(), offset = next.position - name.utf8.count
			// An address, or a file.
			guard !name.isEmpty, !name.hasPrefix("$"), next.peek != UInt8(ascii: "/"), next.peek != UInt8(ascii: ".") else { return }
			if next.peek == UInt8(ascii: ":") {
				guard next.position + 1 < end, bytes[next.position + 1] == next.peek else { return }
				_ = type()
			} else if isMethod || next.peek == UInt8(ascii: "(") {
				references.append(Reference(owner: nil, name: Place(name: name, offset: offset), kind: .method))
			} else {
				_ = type()
			}
		}

		/// The member after `::`.
		private mutating func member(of owner: String) {
			var next = self
			next.position += 2
			let isProperty = next.eat("$"), offset = next.position, name = next.word()
			// `Foo::BAR_*` are more of them.
			guard !name.isEmpty, !name.contains("$"), !name.contains("\\"), next.peek != UInt8(ascii: "*") else { return }
			references.append(Reference(owner: owner, name: Place(name: name, offset: offset),
			                            kind: isProperty ? .property : next.peek == UInt8(ascii: "(") ? .method : .constant))
		}

		/// `$flag is true ? A : B` or `T is A ? B : C`: either of the results.
		private mutating func conditional(depth: Int) -> PHPType? {
			var copy = self
			guard !copy.word().isEmpty else { return nil }
			copy.spaces()
			guard copy.word() == "is" else { return nil }
			copy.spaces()
			var asked = copy
			if asked.word() == "not" {
				asked.spaces()
				copy = asked
			}
			_ = copy.type(depth: depth + 1)
			copy.spaces()
			guard copy.eat("?") else { return nil }
			copy.spaces()
			var result = copy.type(depth: depth + 1)
			copy.spaces()
			guard copy.eat(":") else { return nil }
			copy.spaces()
			result.add(copy.type(depth: depth + 1))
			self = copy
			return result
		}

		/// `A, covariant B>`, after the opening bracket.
		private mutating func arguments(depth: Int) -> [PHPType] {
			var result: [PHPType] = []
			repeat {
				spaces()
				if peek == UInt8(ascii: ">") { break }
				var variance = self
				if ["covariant", "contravariant"].contains(variance.word()), variance.peek == 0x20 {
					variance.spaces()
					self = variance
				}
				if eat("*") { result.append(PHPType()) } else { result.append(type(depth: depth + 1)) }
				spaces()
			} while eat(",") && result.count < 16
			_ = eat(">")
			return result
		}

		/// `{id: int, 'user'?: User, Foo}`.
		private mutating func fields(depth: Int) -> [PHPType.Field] {
			var result: [PHPType.Field] = []
			let start = self
			_ = eat("{")
			while result.count < PHPType.maxFields {
				spaces()
				if eat("}") { return result }
				if eat(".") {
					// `...` and `...<string, mixed>`.
					skip { $0 == UInt8(ascii: ".") }
					if eat("<") { _ = arguments(depth: depth) }
				} else {
					var key = self
					let name = peek == UInt8(ascii: "'") || peek == UInt8(ascii: "\"") ? key.quoted() : key.word()
					key.spaces()
					_ = key.eat("?")
					key.spaces()
					if key.eat(":"), key.peek != UInt8(ascii: ":") {
						key.spaces()
						self = key
						result.append(.init(name: name, type: type(depth: depth + 1)))
					} else {
						result.append(.init(name: String(result.count), type: type(depth: depth + 1)))
					}
				}
				spaces()
				if !eat(","), peek != UInt8(ascii: "}") { break }
			}
			// Something else than a list of keys.
			self = start
			balanced("{", "}")
			return result
		}

		/// `(A, B $b): C`, the types of the parameters and of the result.
		mutating func signature(depth: Int) -> [PHPType] {
			let start = self
			_ = eat("(")
			var result: [PHPType] = []
			while result.count < 16 {
				spaces()
				if peek == UInt8(ascii: ")") { break }
				result.append(type(depth: depth + 1))
				_ = variable()
				skip { $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "=") || $0 == UInt8(ascii: "&") }
				spaces()
				if !eat(",") { break }
			}
			if !eat(")") {
				self = start
				balanced("(", ")")
			}
			var after = self
			after.spaces()
			guard after.eat(":") else { return result + [PHPType()] }
			after.spaces()
			self = after
			return result + [atom(depth: depth + 1)]
		}

		private mutating func quoted() -> String {
			let quote = peek
			position += 1
			let start = position
			skip { $0 != quote && $0 != 0x0A }
			let text = String(decoding: bytes[start..<position], as: UTF8.self)
			if peek == quote { position += 1 }
			return text
		}

		private mutating func balanced(_ open: Character, _ close: Character) {
			var depth = 0
			repeat {
				if eat(open) {
					depth += 1
				} else if eat(close) {
					depth -= 1
				} else {
					position += 1
				}
			} while depth > 0 && position < end
		}
	}
}

nonisolated extension PHPSyntaxTree {
	/// The token index of the doc comment right before `token`.
	func docComment(before token: Int) -> Int? {
		var i = token - 1
		while i >= 0, i < tokens.count, tokens[i].isTrivia {
			if tokens[i].kind == .docComment { return i }
			i -= 1
		}
		return nil
	}

	/// The tags of the doc comment of a node.
	func documentation(of node: Int) -> PHPDocComment? {
		docComment(before: Int(nodes[node].firstToken)).map { PHPDocComment(text(of: tokens[$0])) }
	}

	/// The type written as a child of a parameter, property or `.returnType` node.
	func writtenType(of node: Int) -> PHPType {
		var names: [String] = []
		let types: Set<PHPNodeKind> = [.namedType, .nullableType, .unionType, .intersectionType]
		var stack = children(of: node).filter { types.contains(nodes[$0].kind) }
		while let current = stack.popLast() {
			if nodes[current].kind == .namedType {
				names.append(text(of: current))
			} else {
				stack += children(of: current).reversed()
			}
		}
		return PHPType(classes: PHPType.unique(names))
	}
}
