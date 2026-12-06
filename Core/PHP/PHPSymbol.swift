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
	/// Positions of the parameters taken by reference, for functions and methods.
	public var referenceParameters: [Int] = []
}
