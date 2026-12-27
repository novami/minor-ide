/// The places of one variable in a template, and what of them the template makes itself.
nonisolated struct LatteScopes {
	/// A tag that gives the variable a value.
	struct Binding {
		/// The tag with all it reaches.
		let whole: Range<Int>
		/// Where the variable has that value for sure.
		let covered: [Range<Int>]
	}

	/// `{define name, $variable}`, which has a variable of its own.
	struct Define {
		let name: String
		let range: Range<Int>
	}

	/// Without the `$`.
	private(set) var all: [Range<Int>] = []
	private(set) var bindings: [Binding] = []
	private(set) var defines: [Define] = []
	/// The blocks inside of `{embed}`.
	private(set) var embeds: [Range<Int>] = []

	/// Those outside of `defines`.
	var outer: [Range<Int>] { all.filter { range in !defines.contains { $0.range.contains(range.lowerBound) } } }

	/// Whether some place may read what the template was given.
	var isFree: Bool { outer.contains { range in !bindings.contains { $0.covered.contains { $0.contains(range.lowerBound) } } } }

	init(_ name: String, _ source: [UInt8], _ template: LatteTemplate) {
		all = Self.pieces(template).flatMap { Self.variables(source, $0.range) }.filter { source[$0].elementsEqual(name.utf8) }.sorted { $0.lowerBound < $1.lowerBound }
		guard !all.isEmpty else { return }
		let pairs = template.pairs(end: source.count)
		embeds = pairs.filter { $0.tag.name == "embed" }.map { $0.tag.range.upperBound..<$0.range.upperBound }
		let elements = template.attributes.filter { Self.enclosing.contains(Self.bare($0.name)) }.map { ($0, template.element(of: $0, in: source)) }
		func end(of tag: LatteTemplate.Tag) -> Int { pairs.first { $0.tag == tag }?.range.upperBound ?? source.count }
		/// The end of the innermost tag or element around.
		func scopeEnd(_ at: Int, besides tag: LatteTemplate.Tag? = nil) -> Int {
			let around = pairs.filter { $0.tag != tag }.map(\.range) + elements.compactMap(\.1)
			guard let inner = around.filter({ $0.lowerBound < at && at < $0.upperBound }).min(by: { $0.upperBound < $1.upperBound }) else { return source.count }
			// Another branch does not have it.
			let branch = template.tags.first { branch in
				Self.branches.contains(branch.name) && (branch.name != "default" || branch.arguments.isEmpty) && branch.range.lowerBound > at && inner.contains(branch.range.lowerBound)
					&& !pairs.contains { $0.range.lowerBound > inner.lowerBound && $0.range.contains(branch.range.lowerBound) }
			}
			return branch?.range.lowerBound ?? inner.upperBound
		}
		func inside(_ range: Range<Int>) -> [Range<Int>] { all.filter { range.contains($0.lowerBound) } }
		for tag in template.tags where !tag.closing {
			let own = inside(tag.arguments)
			guard !own.isEmpty else { continue }
			switch tag.name {
			case "foreach":
				if let start = Self.afterAs(source, tag.arguments), own.contains(where: { $0.lowerBound > start }) { bind(tag.range.lowerBound, start..<end(of: tag)) }
			case "for": bind(tag.range.lowerBound, tag.arguments.lowerBound..<end(of: tag))
			case "var", "capture", "do", "php":
				let isCode = ["do", "php"].contains(tag.name), made = Self.declared(source, tag.arguments, own).filter { !isCode || Self.isAssigned(source, $0.upperBound..<tag.arguments.upperBound) }
				if !made.isEmpty { bindings.append(Binding(whole: tag.range.lowerBound..<scopeEnd(tag.range.lowerBound, besides: tag), covered: made + [tag.range.upperBound..<scopeEnd(tag.range.lowerBound, besides: tag)])) }
			case "define":
				guard !Self.declared(source, tag.arguments, own).isEmpty, let word = LatteNavigation.words(source[tag.arguments]).first else { continue }
				defines.append(Define(name: word.withoutHash.text, range: tag.range.lowerBound..<end(of: tag)))
			default: continue
			}
		}
		for (attribute, element) in elements where Self.bare(attribute.name) == "foreach" {
			guard let start = Self.afterAs(source, attribute.value), inside(attribute.value).contains(where: { $0.lowerBound > start }) else { continue }
			let range = element ?? attribute.value.lowerBound..<source.count
			// Other attributes of the element, also those before, are read in the loop.
			bindings.append(Binding(whole: range, covered: [range.lowerBound..<attribute.value.lowerBound, start..<range.upperBound]))
		}
	}

	private mutating func bind(_ start: Int, _ covered: Range<Int>) {
		bindings.append(Binding(whole: start..<max(covered.upperBound, start), covered: [covered]))
	}

	/// The tags around a place that share the variable.
	func region(around place: Int) -> Range<Int>? {
		guard var result = bindings.map(\.whole).first(where: { $0.contains(place) }) else { return nil }
		var count = -1
		while count != result.count {
			count = result.count
			for range in bindings.map(\.whole) where range.overlaps(result) { result = min(range.lowerBound, result.lowerBound)..<max(range.upperBound, result.upperBound) }
		}
		return result
	}

	// MARK: Text

	private static let enclosing: Set<String> = ["foreach", "for", "while", "if", "ifset", "ifchanged", "block", "define", "snippet", "snippetArea"]

	private static let branches: Set<String> = ["else", "elseif", "elseifset", "case", "default"]

	private static func bare(_ name: String) -> String {
		["inner-", "tag-"].first { name.hasPrefix($0) }.map { String(name.dropFirst($0.count)) } ?? name
	}

	private static func pieces(_ template: LatteTemplate) -> [(name: String, range: Range<Int>)] {
		template.tags.filter { !$0.closing }.map { ($0.name, $0.arguments) } + template.attributes.map { ($0.name, $0.value) }
	}

	/// The places of all variables by their name.
	static func names(_ source: [UInt8], _ template: LatteTemplate) -> [String: [Range<Int>]] {
		Dictionary(grouping: pieces(template).flatMap { variables(source, $0.range) }) { String(decoding: source[$0], as: UTF8.self) }
	}

	/// Variables of the code in a range, also inside of double quotes.
	private static func variables(_ source: [UInt8], _ range: Range<Int>) -> [Range<Int>] {
		var result: [Range<Int>] = []
		scan(source, range) { at, isString, _ in
			guard source[at] == UInt8(ascii: "$"), at + 1 < range.upperBound else { return }
			// `Foo::$name` is a property.
			if !isString, at >= range.lowerBound + 2, source[at - 1] == UInt8(ascii: ":"), source[at - 2] == UInt8(ascii: ":") { return }
			var end = at + 1
			while end < range.upperBound, PHPCompletion.isWord(source[end]) { end += 1 }
			if end > at + 1 { result.append(at + 1..<end) }
		}
		return result
	}

	/// Those that get a value: `$a` and `$b` of `{var $a = $c, int $b = 1}`.
	private static func declared(_ source: [UInt8], _ range: Range<Int>, _ places: [Range<Int>]) -> [Range<Int>] {
		var result: [Range<Int>] = [], isValue = false
		scan(source, range) { at, isString, depth in
			guard !isString, depth == 0 else { return }
			switch source[at] {
			case UInt8(ascii: ","): isValue = false
			case UInt8(ascii: "="), UInt8(ascii: "("), UInt8(ascii: "-"), UInt8(ascii: "["): isValue = true
			case UInt8(ascii: "$"):
				if !isValue, let place = places.first(where: { $0.lowerBound == at + 1 }) { result.append(place) }
			default: break
			}
		}
		return result
	}

	private static func isAssigned(_ source: [UInt8], _ rest: Range<Int>) -> Bool {
		let next = source[rest].drop(while: \.isASCIISpace).prefix(2)
		return next.first == UInt8(ascii: "=") && !"=>".utf8.contains(next.dropFirst().first ?? 0)
	}

	/// The byte after ` as ` of a loop.
	private static func afterAs(_ source: [UInt8], _ range: Range<Int>) -> Int? {
		var result: Int?
		scan(source, range) { at, isString, depth in
			guard result == nil, !isString, depth == 0, at > range.lowerBound, at + 2 < range.upperBound, source[at - 1].isASCIISpace, source[at + 2].isASCIISpace || source[at + 2] == UInt8(ascii: "["),
			      source[at] | 0x20 == UInt8(ascii: "a"), source[at + 1] | 0x20 == UInt8(ascii: "s") else { return }
			result = at + 2
		}
		return result
	}

	/// Visits the bytes outside of comments and single quotes with the number of brackets around them.
	private static func scan(_ source: [UInt8], _ range: Range<Int>, _ visit: (_ at: Int, _ isString: Bool, _ depth: Int) -> Void) {
		var i = range.lowerBound, depth = 0, isString = false
		while i < range.upperBound {
			let byte = source[i]
			if isString {
				if byte == UInt8(ascii: "\\") {
					i += 2
					continue
				}
				if byte == UInt8(ascii: "\"") { isString = false } else { visit(i, true, depth) }
			} else if byte == UInt8(ascii: "'") {
				i += 1
				while i < range.upperBound, source[i] != byte { i += source[i] == UInt8(ascii: "\\") ? 2 : 1 }
			} else if byte == UInt8(ascii: "\"") {
				isString = true
			} else if byte == UInt8(ascii: "/"), i + 1 < range.upperBound, source[i + 1] == UInt8(ascii: "*") {
				i += 2
				while i + 1 < range.upperBound, source[i] != UInt8(ascii: "*") || source[i + 1] != UInt8(ascii: "/") { i += 1 }
				i += 1
			} else {
				if ")]}".utf8.contains(byte) { depth -= 1 }
				visit(i, false, depth)
				if "([{".utf8.contains(byte) { depth += 1 }
			}
			i += 1
		}
	}
}
