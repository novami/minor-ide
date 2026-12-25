/// The kinds of values a type written in the code allows, without the names of classes. Small enough to be
/// kept for every function in the index.
nonisolated struct PHPNative: OptionSet, Sendable {
	let rawValue: UInt8
	static let null = Self(rawValue: 1 << 0)
	static let bool = Self(rawValue: 1 << 1)
	static let int = Self(rawValue: 1 << 2)
	static let float = Self(rawValue: 1 << 3)
	static let string = Self(rawValue: 1 << 4)
	static let array = Self(rawValue: 1 << 5)
	static let object = Self(rawValue: 1 << 6)
	/// A parameter taken by reference. Alone, as what a function gives, it stands for `never`.
	static let byReference = Self(rawValue: 1 << 7)

	static let any = Self(rawValue: 0x7F)
	static let scalar: Self = [.bool, .int, .float, .string]
	static let callable: Self = [.string, .array, .object]
	static let never = Self.byReference

	/// The parameters of a function, one byte for each. An empty one is not known.
	struct Parameters: Equatable, Sendable {
		private var bits: UInt64 = 0

		subscript(position: Int) -> PHPNative {
			get { (0..<8).contains(position) ? PHPNative(rawValue: UInt8(truncatingIfNeeded: bits >> UInt64(position * 8))) : [] }
			set {
				guard (0..<8).contains(position) else { return }
				bits = bits & ~(0xFF << UInt64(position * 8)) | UInt64(newValue.rawValue) << UInt64(position * 8)
			}
		}
	}

	/// As in the code: `int|string|null`.
	var names: String {
		let all: [(Self, String)] = [(.array, "array"), (.object, "object"), (.string, "string"), (.int, "int"), (.float, "float"), (.bool, "bool"), (.null, "null")]
		return all.filter { contains($0.0) }.map(\.1).joined(separator: "|")
	}

	/// Whether a value given to this type is refused for certain. Without strict types PHP converts scalars,
	/// though not a text that is no number.
	func refuses(_ given: PHPNative, strict: Bool, isWord: Bool = false) -> Bool {
		guard !isEmpty, !given.isEmpty else { return false }
		var taken = self
		if contains(.float) { taken.insert(.int) }
		if !strict, !isDisjoint(with: .scalar), subtracting(.null) != .callable {
			taken.formUnion(isWord && isDisjoint(with: [.string, .bool]) ? [.bool, .int, .float] : .scalar)
			if contains(.string) { taken.insert(.object) }
		}
		return taken.isDisjoint(with: given)
	}
}

nonisolated extension PHPSyntaxTree {
	/// The type written at a parameter, or in `.returnType`, nil when there is none.
	func native(of node: Int) -> PHPNative? {
		children(of: node).lazy.compactMap { native(type: $0) }.first
	}

	private func native(type node: Int) -> PHPNative? {
		switch nodes[node].kind {
		case .nullableType: return native(of: node).map { $0.union(.null) }
		case .unionType: return children(of: node).reduce(into: PHPNative()) { $0.formUnion(native(type: $1) ?? .any) }
		case .intersectionType: return .object
		case .namedType:
			return switch text(of: node).lowercased() {
			case "null": .null
			case "bool", "true", "false": .bool
			case "int": .int
			case "float": .float
			case "string": .string
			case "array": .array
			case "iterable": [.array, .object]
			case "callable": .callable
			case "mixed": .any
			case "never": .never
			// Its result is null, but nobody means to use it.
			case "void": []
			default: .object
			}
		default: return nil
		}
	}

	/// The types of the parameters of a function.
	func parameters(of function: Int) -> PHPNative.Parameters {
		var result = PHPNative.Parameters()
		for (position, parameter) in (child(function, .parameterList).map { children(of: $0, .parameter) } ?? []).prefix(8).enumerated() {
			let modifiers = nodes[parameter].modifiers
			var type = native(of: parameter) ?? .any
			// `Foo $a = null` takes null too.
			if let last = children(of: parameter).last, nodes[last].kind == .name, text(of: last).lowercased() == "null" { type.insert(.null) }
			if modifiers.contains(.byReference) { type.insert(.byReference) }
			guard modifiers.contains(.variadic) else {
				result[position] = type
				continue
			}
			for rest in position..<8 { result[rest] = type }
		}
		return result
	}

	/// `@deprecated` at the start of a line of the doc comment, or `#[Deprecated]`.
	func isDeprecated(_ node: Int) -> Bool {
		if children(of: node, .attributeGroup).contains(where: { children(of: $0, .attribute).contains { child($0, .name).map { PHPDefinition.short(text(of: $0)).lowercased() } == "deprecated" } }) { return true }
		guard let comment = docComment(before: Int(nodes[node].firstToken)) else { return false }
		return Self.isDeprecated(comment: source[Int(tokens[comment].start)..<Int(tokens[comment].end)])
	}

	private static func isDeprecated(comment: ArraySlice<UInt8>) -> Bool {
		let tag = Array("@deprecated".utf8)
		var at = comment.startIndex
		while let sign = comment[at...].firstIndex(of: tag[0]) {
			at = sign + 1
			guard comment[sign...].starts(with: tag) else { continue }
			let before = comment[..<sign].last { $0 != UInt8(ascii: " ") && $0 != UInt8(ascii: "\t") }
			if before == UInt8(ascii: "*") || before == UInt8(ascii: "\n") { return true }
		}
		return false
	}
}
