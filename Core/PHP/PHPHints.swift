import Foundation

/// What PHP code does not say where it is read: the names of the parameters that literal values are
/// for, and the class a variable gets from a call.
nonisolated extension PHPMemberInspector {
	/// Where a name says nothing already.
	private static let values: Set<PHPNodeKind> = [.literal, .interpolatedString, .arrayLiteral, .unary]
	private static let constants: Set<String> = ["true", "false", "null"]

	/// `read` gives the source of an indexed file.
	static func hints(in tree: PHPSyntaxTree, path: String, index: PHPIndex, read: (String) -> [UInt8]?) -> [InlayHint] {
		var inspector = PHPMemberInspector(tree: tree, path: path, index: index)
		var files = [path: tree.source], hints: [InlayHint] = []
		inspector.visit { inspector, node in
			switch tree.nodes[node].kind {
			case .call, .newExpression, .methodCall, .staticCall:
				guard let list = tree.child(node, .argumentList) else { return }
				let arguments = tree.children(of: list)
				let shown = arguments.indices.filter { at in
					let argument = arguments[at]
					return values.contains(tree.nodes[argument].kind)
						|| tree.nodes[argument].kind == .name && constants.contains(tree.text(of: argument).lowercased())
				}
				guard !shown.isEmpty, let found = inspector.callee(of: node)?.declared.first else { return }
				if files[found.path] == nil { files[found.path] = read(found.path) }
				guard let source = files[found.path] else { return }
				let names = parameters(of: found.symbol, in: source)
				// The only parameter is what the function is named after.
				guard names.count > 1 else { return }
				for at in shown where at < names.count {
					hints.append(InlayHint(offset: Int(tree.tokens[Int(tree.nodes[arguments[at]].firstToken)].start), label: names[at] + ":"))
				}
			case .assignment:
				let sides = tree.children(of: node)
				guard sides.count == 2, tree.nodes[sides[0]].kind == .variable, [.call, .methodCall, .staticCall].contains(tree.nodes[sides[1]].kind),
				      let classes = inspector.resultClasses(of: sides[1]) else { return }
				let end = Int(tree.tokens[Int(tree.nodes[sides[0]].endToken) - 1].end)
				hints.append(InlayHint(offset: end, label: InlayHint.shortened(classes.map(PHPDefinition.short).joined(separator: "|"))))
			default: break
			}
		}
		return hints
	}

	/// The names of the parameters, without `$`. Empty when the declaration is not where the index has it.
	static func parameters(of symbol: PHPSymbol, in source: [UInt8]) -> [String] {
		let end = min(Int(symbol.range.upperBound), source.count)
		var at = Int(symbol.nameRange.upperBound)
		while at < end, source[at] != UInt8(ascii: "(") { at += 1 }
		let start = at + 1
		var depth = 0, quote: UInt8?
		while at < end {
			let byte = source[at]
			if let open = quote {
				if byte == UInt8(ascii: "\\") { at += 1 } else if byte == open { quote = nil }
			} else {
				switch byte {
				case UInt8(ascii: "'"), UInt8(ascii: "\""): quote = byte
				case UInt8(ascii: "("): depth += 1
				case UInt8(ascii: ")"):
					depth -= 1
					if depth == 0 {
						return (PHPChangeSignature.parameters(of: String(decoding: source[start..<at], as: UTF8.self)) ?? [])
							.map { ($0.variadic ? "..." : "") + $0.name.dropFirst() }
					}
				default: break
				}
			}
			at += 1
		}
		return []
	}
}
