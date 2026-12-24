import Foundation

/// Quick Actions (⌥↩) in a PHP file without a language server: fixes for the problem at the
/// caret (import an unknown class, remove an unused import) and code generated into the class
/// around it (constructor, getters and setters, methods of its interfaces and abstract parents).
nonisolated public enum PHPQuickActions {
	public struct Action: Equatable, Sendable {
		public enum Kind: Equatable, Sendable { case fix, generate }
		public let title: String
		public let kind: Kind
		/// Byte ranges of the source and their new text, not overlapping.
		public let edits: [Edit]
	}

	public struct Edit: Equatable, Sendable {
		public let range: Range<Int>
		public let text: String
	}

	/// `source(path)` gives the text of another indexed file (for the methods to implement).
	public static func actions(at offset: Int, in source: [UInt8], path: String, index: PHPIndex,
	                           unknownNames: Bool, source other: (String) -> [UInt8]?) -> [Action] {
		let tree = PHPParser.parse(source)
		var actions: [Action] = []
		let problems = tree.diagnostics.isEmpty
			? PHPInspection.problems(in: tree, path: path, index: index, unknownNames: unknownNames) : []
		for problem in problems where problem.range.contains(offset) || problem.range.upperBound == offset {
			switch problem.kind {
			case .unknownClass: actions += imports(for: problem, in: source, index: index)
			case .unusedImport: actions += removal(of: problem, in: source)
			default: break
			}
		}
		let symbols = PHPSymbolCollector.symbols(in: tree)
		if let type = symbols.first(where: { $0.kind == .classType && $0.range.contains(Int32(offset)) }) {
			actions += generated(in: type, source: source, index: index, other: other)
		}
		if let (at, lines) = PHPDocGenerator.comment(at: offset, in: tree) {
			let start = source[..<at].lastIndex(of: 10).map { $0 + 1 } ?? 0
			let indent = String(decoding: source[start..<at], as: UTF8.self)
			if indent.allSatisfy(\.isWhitespace) {
				let text = "/**\n" + (lines.isEmpty ? [""] : lines).map { indent + " *" + ($0.isEmpty ? "" : " " + $0) + "\n" }.joined() + indent + " */\n" + indent
				actions.append(Action(title: Strings.quickActions.docComment, kind: .generate, edits: [Edit(range: at..<at, text: text)]))
			}
		}
		return actions
	}

	// MARK: Fixes

	private static func imports(for problem: PHPInspection, in source: [UInt8], index: PHPIndex) -> [Action] {
		let short = problem.name.split(separator: "\\").last.map(String.init) ?? problem.name
		let found = index.declarations(in: [.type], excluding: "") { String(decoding: $0, as: UTF8.self).lowercased() == short.lowercased() }
		let names = Set(found.map(\.symbol.name)).sorted()
		guard let (at, alone) = importPosition(in: source) else { return [] }
		return names.prefix(10).map { name in
			let text = (alone ? "\n" : "") + "use \(name);\n"
			return Action(title: Strings.quickActions.importClass(name: name), kind: .fix, edits: [Edit(range: at..<at, text: text)])
		}
	}

	/// After the last `use` at the top, else after the `namespace` line, else after `<?php`
	/// (`alone`: the first import, set apart by an empty line).
	static func importPosition(in source: [UInt8]) -> (offset: Int, alone: Bool)? {
		var lastUse: Int?, namespace: Int?, opening: Int?
		var start = 0
		while start < source.count {
			let end = source[start...].firstIndex(of: 10).map { $0 + 1 } ?? source.count
			let line = String(decoding: source[start..<end], as: UTF8.self).trimmingCharacters(in: .whitespaces)
			if line.hasPrefix("<?php") || line.hasPrefix("declare(") { opening = end }
			else if line.hasPrefix("namespace ") { namespace = end }
			else if line.hasPrefix("use "), line.hasSuffix(";\n") || line.hasSuffix(";") { lastUse = end }
			else if ["class ", "final ", "abstract ", "readonly ", "interface ", "trait ", "enum ", "function ", "#["]
				.contains(where: line.hasPrefix) { break }
			start = end
		}
		if let lastUse { return (lastUse, false) }
		return (namespace ?? opening).map { ($0, true) }
	}

	private static func removal(of problem: PHPInspection, in source: [UInt8]) -> [Action] {
		let start = source[..<problem.range.lowerBound].lastIndex(of: 10).map { $0 + 1 } ?? 0
		let end = source[problem.range.upperBound...].firstIndex(of: 10).map { $0 + 1 } ?? source.count
		let line = String(decoding: source[start..<end], as: UTF8.self)
		// Only a line importing one name alone, a group stays as it is.
		guard line.range(of: #"^\s*use\s+[^,{;]+;\s*$"#, options: .regularExpression) != nil else { return [] }
		return [Action(title: Strings.quickActions.removeImport(name: problem.name), kind: .fix, edits: [Edit(range: start..<end, text: "")])]
	}

	// MARK: Generate

	private static func generated(in type: PHPSymbol, source: [UInt8], index: PHPIndex,
	                              other: (String) -> [UInt8]?) -> [Action] {
		let end = Int(type.range.upperBound) - 1
		guard end > 0, end < source.count, source[end] == UInt8(ascii: "}") else { return [] }
		let indent = memberIndent(of: type, in: source)
		let at = end..<end
		var actions: [Action] = []
		let methods = Set(type.members.filter { $0.kind == .method }.map { $0.name.lowercased() })
		let properties = type.members.filter { $0.kind == .property && !$0.modifiers.contains(.static) }
			.map { (name: $0.name, type: declaredType(of: $0, in: source)) }

		if !methods.contains("__construct"), !properties.isEmpty {
			let parameters = properties.map { ($0.type.isEmpty ? "" : $0.type + " ") + "$" + $0.name }.joined(separator: ", ")
			let body = properties.map { "\(indent)\(indent)$this->\($0.name) = $\($0.name);\n" }.joined()
			let text = "\n\(indent)public function __construct(\(parameters))\n\(indent){\n\(body)\(indent)}\n"
			actions.append(Action(title: Strings.quickActions.constructor, kind: .generate, edits: [Edit(range: at, text: text)]))
		}
		var accessors = ""
		for property in properties {
			let cap = property.name.prefix(1).uppercased() + property.name.dropFirst()
			let returns = property.type.isEmpty ? "" : ": " + property.type
			if !methods.contains("get" + cap.lowercased()) {
				accessors += "\n\(indent)public function get\(cap)()\(returns)\n\(indent){\n\(indent)\(indent)return $this->\(property.name);\n\(indent)}\n"
			}
			if !methods.contains("set" + cap.lowercased()) {
				let parameter = (property.type.isEmpty ? "" : property.type + " ") + "$" + property.name
				accessors += "\n\(indent)public function set\(cap)(\(parameter)): void\n\(indent){\n\(indent)\(indent)$this->\(property.name) = $\(property.name);\n\(indent)}\n"
			}
		}
		if !accessors.isEmpty {
			actions.append(Action(title: Strings.quickActions.gettersAndSetters, kind: .generate, edits: [Edit(range: at, text: accessors)]))
		}
		let missing = missingMethods(of: type, declared: methods, index: index, other: other)
		if !missing.isEmpty {
			let text = missing.map { "\n\(indent)\($0)\n\(indent){\n\(indent)\(indent)throw new \\LogicException('Not implemented');\n\(indent)}\n" }.joined()
			actions.append(Action(title: Strings.quickActions.implementMethods(count: missing.count), kind: .generate, edits: [Edit(range: at, text: text)]))
		}
		return actions
	}

	/// The heads of the methods of interfaces (and abstract ones of parents) the class lacks,
	/// as their declarations spell them, without `abstract`.
	private static func missingMethods(of type: PHPSymbol, declared: Set<String>, index: PHPIndex,
	                                   other: (String) -> [UInt8]?) -> [String] {
		var heads: [String] = []
		var seen = declared
		var pending = type.implements.map { ($0, true) } + type.extends.map { ($0, false) }
		var visited: Set<String> = []
		while let (name, isInterface) = pending.first {
			pending.removeFirst()
			guard visited.insert(name.lowercased()).inserted, visited.count < 50 else { continue }
			for declaration in index.declarations(of: name, in: .type) {
				let symbol = declaration.symbol
				pending += symbol.implements.map { ($0, true) } + symbol.extends.map { ($0, symbol.kind == .interfaceType) }
				guard let text = other(declaration.path) else { continue }
				for member in symbol.members where member.kind == .method {
					let required = isInterface || symbol.kind == .interfaceType || member.modifiers.contains(.abstract)
					guard required, seen.insert(member.name.lowercased()).inserted,
					      let head = head(of: member, in: text) else { continue }
					heads.append(head)
				}
			}
		}
		return heads
	}

	private static func head(of method: PHPSymbol, in source: [UInt8]) -> String? {
		let range = Int(method.range.lowerBound)..<min(Int(method.range.upperBound), source.count)
		guard !range.isEmpty else { return nil }
		var text = String(decoding: source[range], as: UTF8.self)
		if let body = text.firstIndex(where: { $0 == "{" || $0 == ";" }) { text = String(text[..<body]) }
		text = text.replacingOccurrences(of: #"\babstract\s+"#, with: "", options: .regularExpression)
		text = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
		text = text.trimmingCharacters(in: .whitespaces)
		if !["public", "protected", "private"].contains(where: text.hasPrefix) { text = "public " + text }
		return text
	}

	/// The type written before `$name` in a property declaration, or empty.
	private static func declaredType(of property: PHPSymbol, in source: [UInt8]) -> String {
		let range = Int(property.range.lowerBound)..<min(Int(property.nameRange.lowerBound), source.count)
		guard !range.isEmpty else { return "" }
		let words = String(decoding: source[range], as: UTF8.self)
			.replacingOccurrences(of: #"\b(public|protected|private)(\(set\))?|\b(static|readonly|var|final)\b|\$"#,
			                      with: " ", options: .regularExpression)
		return words.trimmingCharacters(in: .whitespacesAndNewlines)
	}

	/// The indentation of the class's members (that of its first one), a tab without any.
	private static func memberIndent(of type: PHPSymbol, in source: [UInt8]) -> String {
		guard let first = type.members.first else { return "\t" }
		let start = Int(first.range.lowerBound)
		let lineStart = source[..<min(start, source.count)].lastIndex(of: 10).map { $0 + 1 } ?? 0
		let indent = source[lineStart..<start].prefix { $0 == 9 || $0 == 32 }
		return indent.isEmpty ? "\t" : String(decoding: indent, as: UTF8.self)
	}
}
