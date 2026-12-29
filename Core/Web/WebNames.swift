import Foundation

/// Names of HTML and CSS, written by `Tools/web-data.cjs`.
nonisolated struct WebNames: Sendable {
	struct Attribute: Sendable, Equatable {
		let name: String
		/// Written without a value.
		var isFlag = false
		var values: [String] = []
	}

	struct Element: Sendable {
		var attributes: [Attribute]
		/// `<br>` has no closing tag.
		let isVoid: Bool
	}

	private(set) var properties: [String: [String]] = [:]
	private(set) var elements: [String: Element] = [:]
	private(set) var attributes: [Attribute] = []
	private(set) var rules: [String] = []
	private(set) var pseudos: [String] = []

	static let shared = Bundle.main.url(forResource: "names", withExtension: "txt", subdirectory: "WebData")
		.flatMap { try? String(contentsOf: $0, encoding: .utf8) }.map(WebNames.init) ?? WebNames("")

	/// Every property takes these.
	private static let common = ["inherit", "initial", "revert", "unset", "var()"]
	static let latte: [Attribute] = [
		"n:if", "n:else", "n:elseif", "n:ifset", "n:ifcontent", "n:foreach", "n:for", "n:while", "n:first", "n:last", "n:sep", "n:inner-foreach", "n:inner-if", "n:tag-if",
		"n:class", "n:attr", "n:href", "n:name", "n:block", "n:snippet", "n:tag", "n:syntax", "n:nonce", "n:cache", "n:try", "n:translate",
	].map { Attribute(name: $0, isFlag: ["n:else", "n:ifcontent", "n:nonce", "n:cache", "n:try", "n:translate", "n:first", "n:last", "n:sep"].contains($0)) }

	init(_ text: String) {
		var colors: [String] = [], colored: [String] = []
		func list(_ field: Substring) -> [String] { field.split(separator: "|").map(String.init) }
		func attributes(_ field: Substring) -> [Attribute] {
			field.split(separator: "|").map { written in
				let parts = written.split(separator: "=", omittingEmptySubsequences: false)
				let values = parts.count > 1 ? parts[1].split(separator: ",").map(String.init) : []
				return Attribute(name: String(parts[0]), isFlag: parts.count > 1 && values.isEmpty, values: values)
			}
		}
		for line in text.split(separator: "\n") {
			let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
			guard fields.count > 1 else { continue }
			let name = String(fields[1]), more = fields.count > 2 ? fields[2] : "", flag = fields.count > 3 ? fields[3] : ""
			switch fields[0] {
			case "property":
				properties[name] = list(more) + Self.common
				if flag == "color" { colored.append(name) }
			case "colors": colors = list(more) + ["transparent", "currentColor", "rgb()", "hsl()", "oklch()", "color-mix()"]
			case "rule": rules.append(name)
			case "pseudo": pseudos.append(name)
			case "tag": elements[name] = Element(attributes: attributes(more), isVoid: flag == "void")
			case "global": self.attributes = attributes(more)
			default: break
			}
		}
		for name in colored { properties[name]? += colors }
	}

	/// The attributes of an element and those that every one has.
	func attributes(of element: String) -> [Attribute] {
		let own = elements[element]?.attributes ?? [], known = Set(own.map(\.name))
		return own + attributes.filter { !known.contains($0.name) }
	}
}
