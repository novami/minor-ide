import Foundation

/// The doc comment of a function: its parameters, what it returns and throws.
nonisolated public enum PHPDocGenerator {
	/// For the function whose head is at `offset`, or right below an offset outside of any. The place
	/// is the start of its line's code. Nil when it has a comment already.
	static func comment(at offset: Int, in tree: PHPSyntaxTree, below: Bool = false) -> (offset: Int, lines: [String])? {
		var best: Int?
		for node in tree.nodes.indices where tree.nodes[node].kind == .function || tree.nodes[node].kind == .method {
			let start = Int(tree.tokens[Int(tree.nodes[node].firstToken)].start)
			if below {
				guard start >= offset, tree.source[offset..<start].allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) }) else { continue }
				best = node
				break
			}
			let end = tree.child(node, .block).map { Int(tree.tokens[Int(tree.nodes[$0].firstToken)].start) }
				?? Int(tree.tokens[Int(tree.nodes[node].endToken) - 1].end)
			if start <= offset, offset <= end { best = node }
		}
		guard let node = best, tree.docComment(before: Int(tree.nodes[node].firstToken)) == nil else { return nil }
		return (Int(tree.tokens[Int(tree.nodes[node].firstToken)].start), lines(of: node, in: tree))
	}

	private static func lines(of node: Int, in tree: PHPSyntaxTree) -> [String] {
		func type(_ node: Int) -> String? {
			tree.children(of: node).first { [.namedType, .nullableType, .unionType, .intersectionType].contains(tree.nodes[$0].kind) }
				.map { tree.text(of: $0) }.map { $0.hasPrefix("?") ? $0.dropFirst() + "|null" : $0 }
		}
		var lines: [String] = []
		for parameter in tree.child(node, .parameterList).map({ tree.children(of: $0, .parameter) }) ?? [] {
			guard let name = tree.child(parameter, .variable) else { continue }
			let isVariadic = tree.nodes[parameter].modifiers.contains(.variadic)
			lines.append("@param " + (type(parameter) ?? "mixed") + " " + (isVariadic ? "..." : "") + tree.text(of: name))
		}
		if let returned = tree.child(node, .returnType).flatMap(type), returned != "void" { lines.append("@return " + returned) }
		var thrown: [String] = []
		var stack = tree.child(node, .block).map { [$0] } ?? []
		while let next = stack.popLast() {
			if [.closure, .arrowFunction, .classBody, .tryStatement].contains(tree.nodes[next].kind) { continue }
			let children = tree.children(of: next)
			if tree.nodes[next].kind == .throwExpression, let value = children.first, tree.nodes[value].kind == .newExpression,
			   let name = tree.child(value, .name).map({ tree.text(of: $0) }), !thrown.contains(name) { thrown.append(name) }
			stack += children.reversed()
		}
		return lines + thrown.map { "@throws " + $0 }
	}
}
