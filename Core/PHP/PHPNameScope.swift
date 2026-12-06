/// The namespace and imports in effect at one place of a file.
nonisolated struct PHPNameScope {
	/// Without a leading `\`, empty for the global namespace.
	private(set) var namespace = ""
	/// Imports of each kind, keyed by the alias (lowercase except for constants).
	private var imports: [PHPIndex.Space: [String: String]] = [:]

	/// Applies a `.namespace` or `.useDeclaration` node. Other nodes change nothing.
	mutating func apply(_ index: Int, of tree: PHPSyntaxTree) {
		switch tree.nodes[index].kind {
		case .namespace:
			namespace = tree.child(index, .name).map { Self.plain(tree.text(of: $0)) } ?? ""
			imports = [:]
		case .useDeclaration:
			let space = Self.importSpace(index, of: tree, skipping: 1) ?? .type
			for clause in tree.children(of: index, .useClause) {
				let grouped = tree.children(of: clause, .useClause)
				if grouped.isEmpty {
					addImport(clause, of: tree, prefix: "", space)
				} else if let prefix = tree.child(clause, .name) {
					for inner in grouped {
						addImport(inner, of: tree, prefix: Self.plain(tree.text(of: prefix)) + "\\",
						          Self.importSpace(inner, of: tree, skipping: 0) ?? space)
					}
				}
			}
		default: break
		}
	}

	static func plain(_ name: String) -> String {
		name.hasPrefix("\\") ? String(name.dropFirst()) : name
	}

	func qualified(_ name: String) -> String {
		namespace.isEmpty ? name : namespace + "\\" + name
	}

	/// Whether `alias` is imported here (`use` of that kind, or `use function` / `use const`).
	func hasImport(_ alias: String, in space: PHPIndex.Space) -> Bool {
		imports[space]?[space == .constant ? alias : alias.lowercased()] != nil
	}

	/// The fully qualified name of a class referenced here.
	func resolveClass(_ name: String) -> String {
		if name.hasPrefix("\\") { return Self.plain(name) }
		let parts = name.split(separator: "\\", maxSplits: 1).map(String.init)
		guard let first = parts.first else { return name }
		let rest = parts.count > 1 ? "\\" + parts[1] : ""
		if !rest.isEmpty, first.lowercased() == "namespace" { return qualified(parts[1]) }
		if let target = imports[.type]?[first.lowercased()] { return target + rest }
		return qualified(name)
	}

	/// Names a function or constant referenced here may mean, in the order PHP tries them.
	func candidates(_ name: String, in space: PHPIndex.Space) -> [String] {
		// Qualified names resolve their first part like class names, without a fallback.
		if name.contains("\\") { return [resolveClass(name)] }
		if let target = imports[space]?[space == .constant ? name : name.lowercased()] { return [target] }
		return namespace.isEmpty ? [name] : [qualified(name), name]
	}

	private mutating func addImport(_ clause: Int, of tree: PHPSyntaxTree, prefix: String, _ space: PHPIndex.Space) {
		let names = tree.children(of: clause, .name).map { tree.text(of: $0) }
		guard let first = names.first else { return }
		let target = prefix + Self.plain(first)
		guard let alias = names.count > 1 ? names[1] : target.split(separator: "\\").last.map(String.init) else { return }
		imports[space, default: [:]][space == .constant ? alias : alias.lowercased()] = target
	}

	/// The space named by the significant token `skipping` positions into the node:
	/// `function` or `const`, nil for a class import.
	static func importSpace(_ index: Int, of tree: PHPSyntaxTree, skipping: Int) -> PHPIndex.Space? {
		let node = tree.nodes[index]
		var skip = skipping
		for token in tree.tokens[Int(node.firstToken)..<Int(node.endToken)] {
			if token.isTrivia { continue }
			if skip > 0 {
				skip -= 1
				continue
			}
			switch tree.text(of: token).lowercased() {
			case "function": return .function
			case "const": return .constant
			default: return nil
			}
		}
		return nil
	}
}
