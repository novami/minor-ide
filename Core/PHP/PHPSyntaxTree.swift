/// Syntax tree stored as a flat array of nodes. Every node covers a token range and links to its
/// first child and next sibling. Whitespace and comments stay reachable through the tokens.
/// Operators are the tokens between the children. Access chains nest without a limit, so walk
/// the tree iteratively.
nonisolated public enum PHPNodeKind: UInt8, Sendable {
	case file, error, name, variable, inlineHTML
	case literal, interpolatedString, dynamicVariable, parenthesized, arrayLiteral, listExpression, arrayElement
	case assignment, binary, unary, postfix, cast, ternary
	case call, methodCall, staticCall, propertyFetch, staticPropertyFetch, classConstFetch, arrayAccess, argument
	case newExpression, anonymousClass, cloneExpression, yieldExpression, throwExpression
	case closure, closureUse, arrowFunction, matchExpression, matchArm
	case attributeGroup, attribute, argumentList
	case namespace, useDeclaration, useClause, constDeclaration, constElement
	case function, parameterList, parameter, returnType
	case namedType, nullableType, unionType, intersectionType
	case classDeclaration, interfaceDeclaration, traitDeclaration, enumDeclaration
	case extendsClause, implementsClause, classBody
	case traitUse, traitAdaptation, enumCase, classConst, property, propertyElement, propertyHook, method
	case block, expressionStatement, emptyStatement, echo, returnStatement, ifStatement, elseIfClause, elseClause
	case whileStatement, doWhile, forStatement, foreachStatement, switchStatement, caseClause, defaultClause
	case breakStatement, continueStatement, tryStatement, catchClause, finallyClause
	case global, staticVariables, unset, goto, label, declare, haltCompiler
}

nonisolated public struct PHPModifiers: OptionSet, Sendable {
	public let rawValue: UInt16
	public init(rawValue: UInt16) { self.rawValue = rawValue }
	public static let `public` = Self(rawValue: 1 << 0)
	public static let protected = Self(rawValue: 1 << 1)
	public static let `private` = Self(rawValue: 1 << 2)
	public static let `static` = Self(rawValue: 1 << 3)
	public static let abstract = Self(rawValue: 1 << 4)
	public static let final = Self(rawValue: 1 << 5)
	public static let readonly = Self(rawValue: 1 << 6)
	public static let publicSet = Self(rawValue: 1 << 7)
	public static let protectedSet = Self(rawValue: 1 << 8)
	public static let privateSet = Self(rawValue: 1 << 9)
	/// `&` on a function, parameter or hook.
	public static let byReference = Self(rawValue: 1 << 10)
	/// `...` on a parameter.
	public static let variadic = Self(rawValue: 1 << 11)
	/// `#[AllowDynamicProperties]` on a class.
	public static let dynamicProperties = Self(rawValue: 1 << 12)
	/// `@deprecated` or `#[Deprecated]` on a declaration.
	public static let deprecated = Self(rawValue: 1 << 13)
}

nonisolated public struct PHPNode: Sendable {
	public var kind: PHPNodeKind
	public var modifiers: PHPModifiers = []
	/// Indices into `PHPSyntaxTree.tokens`, end exclusive.
	public var firstToken: Int32
	public var endToken: Int32
	/// Node indices, -1 when none.
	public var firstChild: Int32 = -1
	public var nextSibling: Int32 = -1
}

nonisolated public struct PHPDiagnostic: Equatable, Sendable {
	public enum Code: Equatable, Sendable {
		/// A specific token or construct is missing.
		case expected(String)
		case unexpected
		case unterminatedString
		case unterminatedComment
		case tooDeep
		case timeLimit
	}
	public var code: Code
	/// Byte range in the source.
	public var start: Int32
	public var end: Int32
}

nonisolated public struct PHPSyntaxTree: Sendable {
	public let source: [UInt8]
	public let tokens: [PHPToken]
	/// The root `.file` node is at index 0.
	public let nodes: [PHPNode]
	public let diagnostics: [PHPDiagnostic]

	public func children(of index: Int) -> [Int] {
		var result: [Int] = []
		var child = nodes.indices.contains(index) ? Int(nodes[index].firstChild) : -1
		while nodes.indices.contains(child) {
			result.append(child)
			child = Int(nodes[child].nextSibling)
		}
		return result
	}

	public func children(of index: Int, _ kind: PHPNodeKind) -> [Int] {
		children(of: index).filter { nodes[$0].kind == kind }
	}

	/// The first child of a kind.
	public func child(_ index: Int, _ kind: PHPNodeKind) -> Int? {
		children(of: index).first { nodes[$0].kind == kind }
	}

	public func text(of token: PHPToken) -> String {
		String(decoding: source[Int(token.start)..<Int(token.end)], as: UTF8.self)
	}

	/// Source text from the first to the last token of the node.
	public func text(of index: Int) -> String {
		guard nodes.indices.contains(index) else { return "" }
		let node = nodes[index]
		let first = Int(node.firstToken), last = Int(node.endToken) - 1
		guard first <= last, tokens.indices.contains(first), tokens.indices.contains(last) else { return "" }
		return String(decoding: source[Int(tokens[first].start)..<Int(tokens[last].end)], as: UTF8.self)
	}
}

nonisolated extension PHPToken {
	/// Whitespace and comments.
	var isTrivia: Bool { kind == .whitespace || kind == .comment || kind == .docComment }
}
