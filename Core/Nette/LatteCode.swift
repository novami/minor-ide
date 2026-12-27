/// The PHP of a Latte template written as PHP statements, in the order of the template, so
/// that types follow and names resolve like in code. Types come from `{varType}`,
/// `{templateType}`, `{var}`, `{default}`, `{parameters}` and `{define}`, and from the presenter
/// (see `LatteOwners`). The flow is not followed. Of the scopes only that of `{define}`.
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

	/// Where the template gives a variable its value or type.
	private struct Local {
		let name: String
		/// With the `$`.
		let range: Range<Int>
	}

	static let filters = """
	batch breakLines bytes capitalize ceil checkUrl clamp column commas dataStream date escapeUrl explode filter first
	firstUpper floor group implode indent join last length localDate lower merge noescape nocheck noiterator number
	padLeft padRight query random repeat replace replaceRE reverse round slice sort spaceless split strip stripHtml
	striptags substr trim truncate upper webalize
	""".split(whereSeparator: \.isWhitespace).map(String.init)

	private(set) var source = Array("<?php\n".utf8)
	private var segments: [Segment] = []
	/// Stands beside a property whose variable the template also declares anew: such places
	/// may mean either, so a rename only reports them.
	static let rebound = PHPIndex.Declaration(path: "", symbol: PHPSymbol(kind: .property, name: "", nameRange: 0..<0, range: 0..<0))

	/// Variables that are properties of the `{templateType}` class.
	private(set) var bound: [String: [PHPIndex.Declaration]] = [:]
	/// Variables a type or a value was already given to.
	private var declared: Set<String> = []
	private var locals: [Local] = []
	/// The arguments of all tags and attributes, and those that hold types.
	private var arguments: [Range<Int>] = []
	private var types: [Range<Int>] = []
	/// The names of filters, where nothing else can be meant.
	private(set) var filterNames: [Range<Int>] = []
	/// Of a `{define}` the asked place is not in: what it declares stays inside.
	private var hidden = false
	/// Whether the whole template is read, with no place asked about.
	private var whole = false
	/// The place asked about.
	private let asked: Int?
	private let template: [UInt8]

	/// The types of the variables that the presenter gives.
	private(set) var given: [String: PHPType] = [:]

	/// `offset` is the place asked about, nil reads the whole template alike.
	init(template: [UInt8], index: PHPIndex, at offset: Int? = nil, given variables: [LatteVariable] = []) {
		self.template = template
		whole = offset == nil
		asked = offset
		for variable in variables {
			append("$\(variable.name);\n")
			if !variable.places.isEmpty { bound[variable.name] = variable.declarations }
			if !variable.type.isEmpty {
				given[variable.name] = variable.type
				declared.insert(variable.name)
			}
		}
		let parsed = LatteTemplate(source: template)
		var pieces = parsed.tags.filter { !$0.closing }
			.map { Piece(name: $0.name, arguments: $0.arguments) }
		pieces += parsed.attributes.map { attribute in
			var name = attribute.name
			for prefix in ["inner-", "tag-"] where name.hasPrefix(prefix) { name = String(name.dropFirst(prefix.count)) }
			// Only these attributes hold PHP like the tag of the same name.
			let known = ["if", "ifset", "elseif", "foreach", "while", "switch", "case", "class", "attr", "href"]
			if name == "else-if" { name = "elseif" }
			return Piece(name: known.contains(name) ? name : "", arguments: attribute.value)
		}
		let closed = offset.map { place in
			parsed.ranges(of: "define", end: template.count).filter { !($0.lowerBound <= place && place <= $0.upperBound) }
		} ?? []
		for piece in pieces.sorted(by: { $0.arguments.lowerBound < $1.arguments.lowerBound }) {
			hidden = closed.contains { $0.contains(piece.arguments.lowerBound) }
			arguments.append(piece.arguments)
			translate(piece, index: index)
		}
	}

	/// Where the byte `offset` of the template is in `source`, nil outside PHP.
	func offset(of offset: Int) -> Int? {
		segments.first { $0.range.lowerBound <= offset && offset <= $0.range.upperBound }
			.map { $0.php + offset - $0.range.lowerBound }
	}

	/// A range of `source` as a range of the template, nil for what was added.
	func original(_ range: Range<Int32>) -> Range<Int32>? {
		let start = Int(range.lowerBound)
		guard let segment = segments.last(where: { $0.php <= start }) else { return nil }
		let lower = segment.range.lowerBound + start - segment.php
		guard lower + range.count <= segment.range.upperBound else { return nil }
		return Int32(lower)..<Int32(lower + range.count)
	}

	// MARK: Questions

	static func definitions(at offset: Int, template: [UInt8], path: String, index: PHPIndex, database: PHPDatabase? = nil,
	                        given: [LatteVariable] = [], unsaved: @escaping (String) -> [UInt8]? = { _ in nil }) -> [PHPIndex.Declaration] {
		let code = LatteCode(template: template, index: index, at: offset, given: given)
		guard let place = code.offset(of: offset) else { return [] }
		var finder = PHPDefinition(index: index, path: path, unsaved: unsaved, tree: PHPParser.parse(code.source))
		finder.bound = code.bound
		finder.given = code.given
		finder.database = database
		// Nothing is declared by a template itself.
		let found = finder.find(at: place).filter { $0.path != path }
		return found.isEmpty ? code.local(at: offset, path: path) : found
	}

	/// The columns that the name at `offset` stands for.
	static func rowMembers(at offset: Int, template: [UInt8], path: String, index: PHPIndex, database: PHPDatabase,
	                       given: [LatteVariable] = [], unsaved: @escaping (String) -> [UInt8]? = { _ in nil }) -> [PHPDefinition.RowMember] {
		let code = LatteCode(template: template, index: index, at: offset, given: given)
		guard let place = code.offset(of: offset) else { return [] }
		return PHPDefinition.rowMembers(at: place, source: code.source, path: path, index: index, database: database, bound: code.bound, given: code.given, unsaved: unsaved)
	}

	/// The table or column of a database that the name at `offset` stands for.
	static func schemaName(at offset: Int, template: [UInt8], path: String, index: PHPIndex, database: PHPDatabase?, dialect: SQLStatements.Dialect,
	                       given: [LatteVariable] = [], unsaved: @escaping (String) -> [UInt8]? = { _ in nil }) -> SQLCompletion.SchemaName? {
		let code = LatteCode(template: template, index: index, at: offset, given: given)
		guard let place = code.offset(of: offset) else { return nil }
		return PHPDefinition.schemaName(at: place, source: code.source, path: path, index: index, database: database, dialect: dialect, bound: code.bound, given: code.given, unsaved: unsaved)
	}

	/// Where the variable at `offset` got the value or type it has there.
	private func local(at offset: Int, path: String) -> [PHPIndex.Declaration] {
		var start = min(offset, template.count)
		while start > 0, PHPCompletion.isWord(template[start - 1]) { start -= 1 }
		if start < template.count, template[start] == UInt8(ascii: "$") { start += 1 }
		guard start > 0, start <= template.count, template[start - 1] == UInt8(ascii: "$") else { return [] }
		var end = start
		while end < template.count, PHPCompletion.isWord(template[end]) { end += 1 }
		let name = String(decoding: template[start..<end], as: UTF8.self)
		let named = locals.filter { $0.name == name }
		guard let found = named.last(where: { $0.range.lowerBound < start }) ?? named.first else { return [] }
		let range = Int32(found.range.lowerBound)..<Int32(found.range.upperBound)
		return [PHPIndex.Declaration(path: path, symbol: PHPSymbol(kind: .property, name: name, nameRange: range, range: range))]
	}

	/// The code of a template at a place where a tag still being typed may lack its brace.
	private static func typed(template: [UInt8], index: PHPIndex, at offset: Int, given: [LatteVariable]) -> LatteCode {
		let code = LatteCode(template: template, index: index, at: offset, given: given)
		guard !code.arguments.contains(where: { $0.lowerBound <= offset && offset <= $0.upperBound }),
		      !template[offset...].prefix(while: { $0 != 0x0A }).contains(UInt8(ascii: "}")) else { return code }
		var closed = template
		closed.insert(UInt8(ascii: "}"), at: offset)
		return LatteCode(template: closed, index: index, at: offset, given: given)
	}

	/// The same with the place in the code, nil outside of it.
	static func reading(template: [UInt8], index: PHPIndex, at offset: Int, given: [LatteVariable] = []) -> (code: LatteCode, place: Int)? {
		let code = typed(template: template, index: index, at: offset, given: given)
		// The code of a tag ends before the spaces at its end.
		var end = offset
		while end > 0, code.offset(of: end) == nil, template[end - 1].isASCIISpace { end -= 1 }
		return code.offset(of: end).map { (code, $0) }
	}

	/// Members, variables, filters, and classes and functions written with their namespace,
	/// as a template takes no `use`. `ownFilters` are those the project adds.
	static func proposals(at offset: Int, template: [UInt8], path: String, index: PHPIndex, database: PHPDatabase? = nil,
	                      given: [LatteVariable] = [], ownFilters: () -> [PHPProposal] = { [] }, unsaved: @escaping (String) -> [UInt8]? = { _ in nil }) -> PHPProposals {
		guard offset >= 0, offset <= template.count else { return PHPProposals() }
		let code = typed(template: template, index: index, at: offset, given: given), template = code.template
		var start = offset
		while start > 0, PHPCompletion.isWord(template[start - 1]) { start -= 1 }
		let before = template[..<start].suffix(2)
		if before.last == UInt8(ascii: "|"), !before.elementsEqual("||".utf8),
		   code.arguments.contains(where: { $0.lowerBound < start && start <= $0.upperBound }),
		   !code.types.contains(where: { $0.lowerBound < start && start <= $0.upperBound }) {
			let own = ownFilters()
			return PHPProposals(items: own + filters.filter { name in !own.contains { $0.label == name } }.map {
				PHPProposal(label: $0, kind: .function, filterText: $0, insertText: $0)
			})
		}
		guard let place = code.offset(of: offset) else { return PHPProposals() }
		if before.last == UInt8(ascii: "$") || before.elementsEqual("->".utf8) || before.elementsEqual("::".utf8) {
			var members = PHPCompletion.proposals(at: place, source: code.source, path: path, index: index, database: database, given: code.given, unsaved: unsaved)
			members.items.removeAll { $0.importText != nil }
			return members
		}
		var first = start
		while first > 0, PHPCompletion.isWord(template[first - 1]) || template[first - 1] == UInt8(ascii: "\\") { first -= 1 }
		// Not a variable, a member or a number.
		if first > 0, "$>:".utf8.contains(template[first - 1]) { return PHPProposals() }
		if first < offset, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(template[first]) { return PHPProposals() }
		let previous = String(decoding: template[..<first].reversed().drop { $0 == 0x20 }
			.prefix { PHPCompletion.isWord($0) }.reversed(), as: UTF8.self)
		let isType = ["new", "instanceof"].contains(previous)
			|| code.types.contains { $0.lowerBound <= offset && offset <= $0.upperBound }
		var names = PHPCompletion.qualifiedNames(String(decoding: template[first..<offset], as: UTF8.self),
		                                         in: isType ? [.type] : [.type, .function], index: index,
		                                         called: template[offset...].first == UInt8(ascii: "("))
		// Bare words are strings in Latte: only a name that begins like them is meant.
		if !isType {
			let word = String(decoding: template[start..<offset], as: UTF8.self).lowercased()
			names.items.removeAll { !$0.filterText.lowercased().hasPrefix(word) }
		}
		return names
	}

	// MARK: Tags

	private mutating func translate(_ piece: Piece, index: PHPIndex) {
		var arguments = piece.arguments
		if ["=", "_", "translate", "block", "capture", "include"].contains(piece.name) { filterNames += names(ofFiltersIn: arguments) }
		switch piece.name {
		case "=":
			if template[arguments].first == UInt8(ascii: "=") { arguments = arguments.dropFirst() }
			expression(arguments)
		case "_", "translate", "if", "elseif", "ifset", "elseifset", "ifchanged", "while", "iterateWhile", "switch",
		     "do", "php", "dump", "capture", "layout", "extends":
			expression(arguments)
		case "case", "class", "attr", "cache":
			for element in split(arguments) { expression(withoutLabel(element)) }
		case "include", "embed":
			// A bare first word names a block.
			let elements = split(arguments)
			let isBlock = elements.first.map { template[$0].allSatisfy { PHPCompletion.isWord($0) || $0 == UInt8(ascii: "-") } } == true
			for element in elements.dropFirst(isBlock ? 1 : 0) { expression(withoutLabel(element)) }
		case "form", "input", "label", "inputError", "formContainer":
			// The first one names the form or field.
			for element in split(arguments).dropFirst() { expression(withoutLabel(element)) }
		case "link", "plink", "href", "control":
			// The destination is a word of its own unless it is a variable.
			var from = arguments.lowerBound
			if from < arguments.upperBound, template[from] != UInt8(ascii: "$") {
				while from < arguments.upperBound, !" \t\r\n,".utf8.contains(template[from]) { from += 1 }
				while from < arguments.upperBound, " \t\r\n,".utf8.contains(template[from]) { from += 1 }
			}
			for element in split(from..<arguments.upperBound) { expression(withoutLabel(element)) }
		case "foreach":
			foreachVariables(arguments)
			let range = withoutFilters(arguments)
			statement(range, before: "foreach (", after: ")")
		case "for":
			statement(arguments, before: "for (", after: ")")
		case "var", "default", "parameters", "varType":
			if piece.name == "varType" || piece.name == "parameters" { types.append(arguments) }
			for element in split(arguments) {
				declaration(element, isDefault: piece.name == "default", rebinds: piece.name == "var")
			}
		case "define":
			for element in split(arguments).dropFirst() { declaration(element, isDefault: true, rebinds: true) }
		case "templateType":
			types.append(arguments)
			templateType(arguments, index: index)
		default:
			break
		}
	}

	/// The variables after `as`.
	private mutating func foreachVariables(_ range: Range<Int>) {
		guard !hidden, let word = range.dropLast(3).first(where: {
			template[$0..<$0 + 4].elementsEqual(" as ".utf8)
		}) else { return }
		var i = word + 4
		while i < range.upperBound {
			guard template[i] == UInt8(ascii: "$") else {
				i += 1
				continue
			}
			var end = i + 1
			while end < range.upperBound, PHPCompletion.isWord(template[end]) { end += 1 }
			let name = String(decoding: template[i + 1..<end], as: UTF8.self)
			locals.append(Local(name: name, range: i..<end))
			rebind(name, at: i)
			i = end
		}
	}

	/// The variable no longer means the property from here on.
	private mutating func rebind(_ name: String, at place: Int) {
		if let asked, asked < place { return }
		guard let found = bound[name], !found.contains(Self.rebound) else { return }
		bound[name] = whole ? found + [Self.rebound] : nil
	}

	/// `[Type] $name [= value]`. `rebinds` when the variable is a new one from here on.
	private mutating func declaration(_ element: Range<Int>, isDefault: Bool, rebinds: Bool) {
		guard let dollar = element.first(where: { template[$0] == UInt8(ascii: "$") }) else {
			// Only the type is written yet.
			return classNames(in: element)
		}
		var end = dollar + 1
		while end < element.upperBound, PHPCompletion.isWord(template[end]) { end += 1 }
		let name = String(decoding: template[dollar + 1..<end], as: UTF8.self)
		var typeEnd = dollar
		while typeEnd > element.lowerBound, " \t\r\n&.".utf8.contains(template[typeEnd - 1]) { typeEnd -= 1 }
		let type = element.lowerBound..<typeEnd
		let typed = !type.isEmpty && !template[type].contains(UInt8(ascii: "=")) && !name.isEmpty
		if typed {
			types.append(type)
			classNames(in: type)
			let written = String(decoding: template[type], as: UTF8.self)
			if !hidden, !written.contains("*/") { append("/** @var \(written) $\(name) */\n") }
		}
		let rest = withoutFilters(dollar..<element.upperBound)
		if hidden {
			// Only what it reads.
			if let equals = rest.first(where: { template[$0] == UInt8(ascii: "=") }) { statement(equals + 1..<rest.upperBound) }
			return
		}
		if !(isDefault && declared.contains(name)) { locals.append(Local(name: name, range: dollar..<end)) }
		if rebinds && !(isDefault && declared.contains(name)) { rebind(name, at: dollar) }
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
						if let type = member.type.withoutTemplates.text(static: String(own)) { append("/** @var \(type) $\(member.name) */\n") }
						append("$\(member.name);\n")
						declared.insert(member.name)
						bound[member.name] = [PHPIndex.Declaration(path: declaration.path, symbol: member)]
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

	/// The value and the arguments of its filters.
	private mutating func expression(_ range: Range<Int>) {
		let value = withoutFilters(range)
		statement(value)
		var start = value.upperBound
		while start < range.upperBound {
			var from = start + 1
			let filter = withoutFilters(from..<range.upperBound)
			while from < filter.upperBound, PHPCompletion.isWord(template[from]) || template[from] == 0x20 { from += 1 }
			if from < filter.upperBound, template[from] == UInt8(ascii: ":") || template[from] == UInt8(ascii: "(") {
				var to = filter.upperBound
				if template[from] == UInt8(ascii: "("), template[to - 1] == UInt8(ascii: ")") { to -= 1 }
				if from + 1 <= to {
					for argument in split(from + 1..<to) { statement(withoutLabel(argument)) }
				}
			}
			start = filter.upperBound
		}
	}

	/// Every place of the filter, by its name in lowercase: after a `|` outside of strings and types.
	func filters(named name: String) -> [Range<Int>] {
		arguments.flatMap { range -> [Range<Int>] in
			var result: [Range<Int>] = []
			scan(range) { i, _ in
				guard template[i] == UInt8(ascii: "|"), i > range.lowerBound, template[i - 1] != UInt8(ascii: "|"), !types.contains(where: { $0.contains(i) }) else { return true }
				var from = i + 1
				while from < range.upperBound, template[from].isASCIISpace { from += 1 }
				var to = from
				while to < range.upperBound, PHPCompletion.isWord(template[to]) { to += 1 }
				if String(decoding: template[from..<to], as: UTF8.self).lowercased() == name { result.append(from..<to) }
				return true
			}
			return result
		}
	}

	private func names(ofFiltersIn range: Range<Int>) -> [Range<Int>] {
		var result: [Range<Int>] = [], start = withoutFilters(range).upperBound
		while start < range.upperBound {
			var from = start + 1
			while from < range.upperBound, template[from].isASCIISpace { from += 1 }
			var to = from
			while to < range.upperBound, PHPCompletion.isWord(template[to]) { to += 1 }
			if to > from { result.append(from..<to) }
			start = withoutFilters(start + 1..<range.upperBound).upperBound
		}
		return result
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
	private func withoutLabel(_ range: Range<Int>) -> Range<Int> { labeled(range)?.value ?? range }

	/// `name: value`, `name => value` and `'name' => value`.
	private func labeled(_ range: Range<Int>) -> (name: Range<Int>, value: Range<Int>)? {
		var i = range.lowerBound
		let quote = i < range.upperBound && (template[i] == UInt8(ascii: "'") || template[i] == UInt8(ascii: "\"")) ? template[i] : nil
		if quote != nil { i += 1 }
		let start = i
		while i < range.upperBound, PHPCompletion.isWord(template[i]) { i += 1 }
		let name = start..<i
		guard !name.isEmpty else { return nil }
		if let quote {
			guard i < range.upperBound, template[i] == quote else { return nil }
			i += 1
		}
		while i < range.upperBound, template[i].isASCIISpace { i += 1 }
		guard i < range.upperBound else { return nil }
		let next = i + 1 < range.upperBound ? template[i + 1] : 0
		if template[i] == UInt8(ascii: "="), next == UInt8(ascii: ">") {
			i += 2
		} else if quote == nil, template[i] == UInt8(ascii: ":"), next != UInt8(ascii: ":") {
			i += 1
		} else {
			return nil
		}
		while i < range.upperBound, template[i].isASCIISpace { i += 1 }
		return (name, i..<range.upperBound)
	}

	/// The variables that `{include 'file', name: value}` gives to the file.
	func parameters(in arguments: Range<Int>) -> [(name: Range<Int>, value: Range<Int>)] {
		split(arguments).dropFirst().compactMap(labeled).filter { !$0.value.isEmpty }
	}

	/// The names in `{include 'file', name: $value}`, without quotes.
	static func labels(in arguments: Range<Int>, of source: [UInt8]) -> [Range<Int>] {
		guard source[arguments].contains(UInt8(ascii: ",")) else { return [] }
		return LatteCode(arguments: source).parameters(in: arguments).map(\.name)
	}

	/// Only to read the arguments of tags.
	private init(arguments source: [UInt8]) {
		template = source
		asked = nil
	}

	/// The type of a value written in a tag, empty when filters change it. `finder` has to read `source`.
	func type(of value: Range<Int>, _ finder: inout PHPDefinition) -> PHPType {
		guard withoutFilters(value) == value, let place = offset(of: value.lowerBound) else { return PHPType() }
		let tree = finder.tree
		let statement = tree.nodes.indices.first { tree.nodes[$0].kind == .expressionStatement && tree.tokens[Int(tree.nodes[$0].firstToken)].start == Int32(place) }
		return statement.flatMap { tree.children(of: $0).first }.map { finder.type(at: $0) } ?? PHPType()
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
