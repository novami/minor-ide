/// The PHP of a Latte template written as PHP statements, in the order of the template, so
/// that types follow and names resolve like in code. Types come from `{varType}`,
/// `{templateType}`, `{var}`, `{default}`, `{parameters}` and `{define}`; the flow and
/// scopes of the template are not followed.
nonisolated struct LatteCode {
	/// A piece of the template copied into the statements.
	private struct Segment {
		let php: Int
		let range: Range<Int>
	}

	/// One tag or `n:` attribute.
	private struct Piece {
		let name: String
		let arguments: Range<Int>
	}

	private(set) var source = Array("<?php\n".utf8)
	private var segments: [Segment] = []
	/// Variables a type or a value was already given to.
	private var declared: Set<String> = []
	private let template: [UInt8]

	init(template: [UInt8], index: PHPIndex) {
		self.template = template
		let parsed = LatteTemplate(source: template)
		var pieces = parsed.tags.filter { !$0.closing }
			.map { Piece(name: $0.name, arguments: $0.arguments) }
		pieces += parsed.attributes.map { attribute in
			var name = attribute.name
			for prefix in ["inner-", "tag-"] where name.hasPrefix(prefix) { name = String(name.dropFirst(prefix.count)) }
			// Only these attributes hold PHP like the tag of the same name.
			let known = ["if", "ifset", "elseif", "foreach", "while", "switch", "case", "class", "attr"]
			if name == "else-if" { name = "elseif" }
			return Piece(name: known.contains(name) ? name : "", arguments: attribute.value)
		}
		for piece in pieces.sorted(by: { $0.arguments.lowerBound < $1.arguments.lowerBound }) {
			translate(piece, index: index)
		}
	}

	/// Where the byte `offset` of the template is in `source`; nil outside PHP.
	func offset(of offset: Int) -> Int? {
		segments.first { $0.range.lowerBound <= offset && offset <= $0.range.upperBound }
			.map { $0.php + offset - $0.range.lowerBound }
	}

	// MARK: Questions

	static func definitions(at offset: Int, template: [UInt8], path: String, index: PHPIndex,
	                        unsaved: @escaping (String) -> [UInt8]? = { _ in nil }) -> [PHPIndex.Declaration] {
		let code = LatteCode(template: template, index: index)
		guard let place = code.offset(of: offset) else { return [] }
		// Nothing is declared by a template itself.
		return PHPDefinition.find(at: place, source: code.source, path: path, index: index, unsaved: unsaved)
			.filter { $0.path != path }
	}

	/// Members and variables only: classes are written in full in a template, and it takes no `use`.
	static func proposals(at offset: Int, template: [UInt8], path: String, index: PHPIndex,
	                      unsaved: @escaping (String) -> [UInt8]? = { _ in nil }) -> PHPProposals {
		let code = LatteCode(template: template, index: index)
		guard offset >= 0, offset <= template.count, let place = code.offset(of: offset) else { return PHPProposals() }
		var start = offset
		while start > 0, PHPCompletion.isWord(template[start - 1]) { start -= 1 }
		let before = template[..<start].suffix(2)
		guard before.last == UInt8(ascii: "$") || before.elementsEqual("->".utf8) || before.elementsEqual("::".utf8) else {
			return PHPProposals()
		}
		return PHPCompletion.proposals(at: place, source: code.source, path: path, index: index, unsaved: unsaved)
	}

	// MARK: Tags

	private mutating func translate(_ piece: Piece, index: PHPIndex) {
		var arguments = piece.arguments
		switch piece.name {
		case "=":
			if template[arguments].first == UInt8(ascii: "=") { arguments = arguments.dropFirst() }
			expression(arguments)
		case "_", "translate", "if", "elseif", "ifset", "elseifset", "ifchanged", "while", "iterateWhile", "switch",
		     "do", "php", "dump", "capture", "layout", "extends":
			expression(arguments)
		case "case", "class", "attr", "include", "embed":
			for element in split(arguments) { expression(withoutLabel(element)) }
		case "link", "plink", "form":
			// The first one names the destination or the form.
			for element in split(arguments).dropFirst() { expression(withoutLabel(element)) }
		case "foreach":
			statement(withoutFilters(arguments), before: "foreach (", after: ")")
		case "for":
			statement(arguments, before: "for (", after: ")")
		case "var", "default", "parameters", "varType":
			for element in split(arguments) { declaration(element, isDefault: piece.name == "default") }
		case "define":
			for element in split(arguments).dropFirst() { declaration(element, isDefault: true) }
		case "templateType":
			templateType(arguments, index: index)
		default:
			break
		}
	}

	/// `[Type] $name [= value]`.
	private mutating func declaration(_ element: Range<Int>, isDefault: Bool) {
		guard let dollar = element.first(where: { template[$0] == UInt8(ascii: "$") }) else { return }
		var end = dollar + 1
		while end < element.upperBound, PHPCompletion.isWord(template[end]) { end += 1 }
		let name = String(decoding: template[dollar + 1..<end], as: UTF8.self)
		var typeEnd = dollar
		while typeEnd > element.lowerBound, " \t\r\n&.".utf8.contains(template[typeEnd - 1]) { typeEnd -= 1 }
		let type = element.lowerBound..<typeEnd
		let typed = !type.isEmpty && !template[type].contains(UInt8(ascii: "=")) && !name.isEmpty
		if typed {
			classNames(in: type)
			let written = String(decoding: template[type], as: UTF8.self)
			if !written.contains("*/") { append("/** @var \(written) $\(name) */\n") }
		}
		let rest = withoutFilters(dollar..<element.upperBound)
		// A default says nothing about a variable already described.
		if isDefault, !typed, declared.contains(name), let equals = rest.first(where: { template[$0] == UInt8(ascii: "=") }) {
			statement(equals + 1..<rest.upperBound)
			statement(dollar..<end)
		} else {
			statement(rest)
		}
		declared.insert(name)
	}

	/// The public properties of the class become the variables of the template.
	private mutating func templateType(_ arguments: Range<Int>, index: PHPIndex) {
		classNames(in: arguments)
		var level = [String(decoding: template[arguments], as: UTF8.self)]
		let own = level[0].drop { $0 == "\\" }
		var visited: Set<String> = []
		var seen: Set<String> = []
		while !level.isEmpty, visited.count <= PHPDefinition.maxTypes {
			var next: [String] = []
			for name in level where visited.insert(name.lowercased()).inserted {
				for declaration in index.declarations(of: name, in: .type) {
					let symbol = declaration.symbol
					for member in symbol.members where member.kind == .property && seen.insert(member.name).inserted {
						guard member.modifiers.isDisjoint(with: [.private, .protected, .static]) else { continue }
						func full(_ names: [String]) -> String {
							names.map { "\\" + ($0 == "static" ? String(own) : $0) }.joined(separator: "|")
						}
						var types = member.type.classes.isEmpty ? [] : [full(member.type.classes)]
						if !member.type.elements.isEmpty { types.append("array<\(full(member.type.elements))>") }
						if !types.isEmpty { append("/** @var \(types.joined(separator: "|")) $\(member.name) */\n") }
						append("$\(member.name);\n")
						declared.insert(member.name)
					}
					next += symbol.extends + symbol.traits
				}
			}
			level = next
		}
	}

	/// Each class name of a written type, so that it can be asked about.
	private mutating func classNames(in type: Range<Int>) {
		func isName(_ byte: UInt8) -> Bool {
			PHPCompletion.isWord(byte) || byte == UInt8(ascii: "\\") || byte == UInt8(ascii: "-")
		}
		var i = type.lowerBound
		while i < type.upperBound {
			guard isName(template[i]) else {
				i += 1
				continue
			}
			var end = i
			while end < type.upperBound, isName(template[end]) { end += 1 }
			let name = String(decoding: template[i..<end], as: UTF8.self)
			if !PHPType.builtin.contains(name.lowercased()), !name.contains("-"), !("0"..."9").contains(name.prefix(1)) {
				statement(i..<end, before: name.hasPrefix("\\") ? "" : "\\", after: "::class")
			}
			i = end
		}
	}

	// MARK: Pieces

	private mutating func expression(_ range: Range<Int>) {
		statement(withoutFilters(range))
	}

	/// The semicolon goes on its own line, so a comment in the template cannot swallow it.
	private mutating func statement(_ range: Range<Int>, before: String = "", after: String = "") {
		append(before)
		segments.append(Segment(php: source.count, range: range))
		source += template[range]
		append(after + "\n;\n")
	}

	private mutating func append(_ text: String) {
		source += Array(text.utf8)
	}

	/// Up to the first `|` outside brackets and strings.
	private func withoutFilters(_ range: Range<Int>) -> Range<Int> {
		var end = range.upperBound
		scan(range) { i, depth in
			guard depth == 0, template[i] == UInt8(ascii: "|") else { return true }
			// `||` is an operator.
			let next = i + 1 < range.upperBound ? template[i + 1] : 0
			let previous = i > range.lowerBound ? template[i - 1] : 0
			if next == UInt8(ascii: "|") || previous == UInt8(ascii: "|") { return true }
			end = i
			return false
		}
		return range.lowerBound..<end
	}

	/// The parts between commas outside brackets, strings and generic types.
	private func split(_ range: Range<Int>) -> [Range<Int>] {
		var parts: [Range<Int>] = []
		var start = range.lowerBound
		var angles = 0
		var inType = true
		func add(_ end: Int) {
			var from = start, to = end
			while from < to, " \t\r\n".utf8.contains(template[from]) { from += 1 }
			// What is being typed may end in a space.
			while to > from, to < range.upperBound, " \t\r\n".utf8.contains(template[to - 1]) { to -= 1 }
			parts.append(from..<to)
		}
		scan(range) { i, depth in
			switch template[i] {
			case UInt8(ascii: "$"), UInt8(ascii: "="): inType = false
			case UInt8(ascii: "<") where inType: angles += 1
			case UInt8(ascii: ">") where inType && angles > 0: angles -= 1
			case UInt8(ascii: ",") where depth == 0 && angles == 0:
				add(i)
				start = i + 1
				inType = true
			default: break
			}
			return true
		}
		add(range.upperBound)
		return parts
	}

	/// A part without a leading `name:`.
	private func withoutLabel(_ range: Range<Int>) -> Range<Int> {
		var i = range.lowerBound
		while i < range.upperBound, PHPCompletion.isWord(template[i]) { i += 1 }
		guard i > range.lowerBound else { return range }
		while i < range.upperBound, " \t".utf8.contains(template[i]) { i += 1 }
		guard i < range.upperBound, template[i] == UInt8(ascii: ":"),
		      i + 1 >= range.upperBound || template[i + 1] != UInt8(ascii: ":") else { return range }
		i += 1
		while i < range.upperBound, " \t\r\n".utf8.contains(template[i]) { i += 1 }
		return i..<range.upperBound
	}

	/// Calls `visit` for the bytes outside strings and comments with the depth of brackets
	/// around them, until it returns false.
	private func scan(_ range: Range<Int>, _ visit: (Int, Int) -> Bool) {
		var depth = 0
		var i = range.lowerBound
		while i < range.upperBound {
			let byte = template[i]
			switch byte {
			case UInt8(ascii: "'"), UInt8(ascii: "\""):
				i += 1
				while i < range.upperBound, template[i] != byte { i += template[i] == UInt8(ascii: "\\") ? 2 : 1 }
			case UInt8(ascii: "/") where i + 1 < range.upperBound && template[i + 1] == UInt8(ascii: "*"):
				i += 2
				while i + 1 < range.upperBound, template[i] != UInt8(ascii: "*") || template[i + 1] != UInt8(ascii: "/") { i += 1 }
				i += 1
			case UInt8(ascii: "("), UInt8(ascii: "["), UInt8(ascii: "{"):
				depth += 1
			case UInt8(ascii: ")"), UInt8(ascii: "]"), UInt8(ascii: "}"):
				depth -= 1
			default:
				if !visit(i, depth) { return }
			}
			i += 1
		}
	}
}
