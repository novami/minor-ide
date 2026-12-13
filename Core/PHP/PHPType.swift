/// The classes a value may be an instance of. `static` stands for the class a member is used on.
nonisolated public struct PHPType: Equatable, Sendable {
	public var classes: [String] = []
	/// Classes of the values, for arrays and other iterables.
	public var elements: [String] = []

	static let builtin: Set<String> = [
		"array", "bool", "boolean", "callable", "double", "false", "float", "int", "integer", "iterable", "list", "mixed",
		"never", "null", "numeric", "object", "resource", "scalar", "string", "true", "void",
	]

	/// What the code says, refined by what the doc comment adds.
	func refined(by documented: PHPType) -> PHPType {
		PHPType(classes: documented.classes.isEmpty ? classes : documented.classes, elements: documented.elements)
	}

	mutating func add(_ other: PHPType) {
		classes = Self.unique(classes + other.classes)
		elements = Self.unique(elements + other.elements)
	}

	/// The names in order, each once.
	static func unique(_ names: [String]) -> [String] {
		var seen: Set<String> = []
		return names.filter { seen.insert($0).inserted }
	}

	/// Written names made fully qualified. Built-in ones are dropped. `owner` is the surrounding type.
	func resolved(in scope: PHPNameScope, owner: PHPSymbol?) -> PHPType {
		func resolve(_ name: String) -> [String] {
			let lower = name.lowercased()
			switch lower {
			case "static", "$this": return ["static"]
			// In a trait `self` is whoever uses it.
			case "self":
				guard let owner, owner.kind != .traitType, !owner.name.isEmpty else { return ["static"] }
				return [owner.name]
			case "parent": return owner?.extends ?? []
			default:
				// Pseudo types like `class-string` contain a dash.
				if Self.builtin.contains(lower) || lower.contains("-") || lower.hasPrefix("$") { return [] }
				return [scope.resolveClass(name)]
			}
		}
		return PHPType(classes: classes.flatMap(resolve), elements: elements.flatMap(resolve))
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
	var properties: [Member] = []
	var methods: [Member] = []

	init(_ text: String) {
		let bytes = Array(text.utf8)
		var start = 0
		while start < bytes.count {
			let end = bytes[start...].firstIndex(of: 0x0A) ?? bytes.count
			read(Line(bytes: bytes, position: start, end: end))
			start = end + 1
		}
	}

	/// The type of `$name` that a `@var` tag gives, a tag without a name counts when `unnamed`.
	func variable(_ name: String, unnamed: Bool) -> PHPType? {
		variables.first { $0.name == name }?.type ?? (unnamed ? variables.first { $0.name == nil }?.type : nil)
	}

	private mutating func read(_ start: Line) {
		var line = start
		line.skip { $0 == 0x20 || $0 == 0x09 || $0 == UInt8(ascii: "*") || $0 == UInt8(ascii: "/") }
		guard line.eat("@") else { return }
		let tag = line.word()
		line.spaces()
		switch tag {
		case "var":
			let type = line.type()
			variables.append((line.variable()?.name, type))
		case "param":
			let type = line.type()
			if let name = line.variable()?.name { parameters[name] = type }
		case "return":
			returns = line.type()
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
			} else if !name.isEmpty, !name.contains("$") {
				methods.append(Member(name: name, type: type, isStatic: isStatic, offset: offset))
			}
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

		var peek: UInt8 { position < end ? bytes[position] : 0 }

		mutating func skip(_ matches: (UInt8) -> Bool) {
			while position < end, matches(bytes[position]) { position += 1 }
		}

		mutating func spaces() {
			skip { $0 == 0x20 || $0 == 0x09 }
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
			if eat("(") {
				result = type(depth: depth + 1)
				_ = eat(")")
			} else {
				let name = word()
				guard !name.isEmpty else { return result }
				result.classes = [name]
				if eat("<") {
					var last = PHPType()
					repeat {
						spaces()
						last = type(depth: depth + 1)
						spaces()
					} while eat(",")
					_ = eat(">")
					result.elements = last.classes
				}
				// Array shapes and callable signatures name no class of the value.
				if peek == UInt8(ascii: "{") { balanced("{", "}") }
				if peek == UInt8(ascii: "(") {
					balanced("(", ")")
					if eat(":") {
						spaces()
						_ = atom(depth: depth + 1)
					}
				}
			}
			while eat("[") {
				_ = eat("]")
				result = PHPType(elements: result.classes)
			}
			return result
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
