/// A declaration found in a PHP file. Names of types, functions and global constants are fully
/// qualified without a leading `\`. Member names are plain (properties without `$`).
nonisolated public struct PHPSymbol: Equatable, Sendable {
	public enum Kind: Equatable, Sendable {
		case classType, interfaceType, traitType, enumType, function, constant
		case method, property, classConstant, enumCase
	}

	public var kind: Kind
	public var name: String
	public var modifiers: PHPModifiers = []
	/// Byte range of the name in the source.
	public var nameRange: Range<Int32>
	/// Byte range of the whole declaration, without its doc comment.
	public var range: Range<Int32>
	/// Fully qualified names, for types only.
	public var extends: [String] = []
	public var implements: [String] = []
	public var traits: [String] = []
	public var members: [PHPSymbol] = []
	/// Of the value of a property or enum case, or what a function or method returns.
	public var type = PHPType()
	/// How many arguments a function or method takes, nil when the code does not say.
	public var arity: PHPArity?
	/// The written types of the parameters, and of what a function or method returns.
	var accepts = PHPNative.Parameters()
	var gives = PHPNative()
	/// Templates and what depends on them, nil for most declarations.
	public var generics: PHPGenerics?
}

/// How many arguments a call may have.
nonisolated public struct PHPArity: Equatable, Sendable {
	public var required: Int16
	/// Nil for any number: `...$rest`, or a function that asks for all its arguments.
	public var maximum: Int16?
}
