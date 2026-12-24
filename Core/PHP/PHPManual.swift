import Foundation

/// Pages of the official PHP manual. php.net chooses the language by the browser, and offers
/// similar names where a page is missing.
nonisolated enum PHPManual {
	/// Described with the interface they come from, on the pages of `DateTime`.
	private static let dates: Set<String> = ["datetimeimmutable", "datetimeinterface"]
	private static let dateMethods: Set<String> = ["format", "diff", "getoffset", "gettimestamp", "gettimezone", "getmicrosecond"]
	/// Other magic methods have no page.
	private static let magic: Set<String> = ["__construct", "__destruct", "__tostring", "__invoke", "__get", "__set", "__isset", "__unset", "__call"]

	struct Page {
		let url: URL
		/// What the function or method does, in one English sentence of the manual.
		let description: String?
	}

	/// The page of a built-in declaration. `types` are the types of its file, to find the one of a member.
	/// Nil for a constant, which has no page of its own, and for extensions the manual leaves out.
	static func page(of symbol: PHPSymbol, among types: [PHPSymbol]) -> Page? {
		let type = types.first { $0.range.contains(symbol.range.lowerBound) && $0.kind != .function && $0.kind != .constant }
		guard let name = name(of: symbol, in: type), let url = URL(string: "https://www.php.net/" + name) else { return nil }
		return Page(url: url, description: descriptions?[name])
	}

	/// What a built-in function or method of `type` does.
	static func description(of symbol: PHPSymbol, in type: PHPSymbol? = nil) -> String? {
		guard symbol.kind == .function || symbol.kind == .method, let descriptions else { return nil }
		return name(of: symbol, in: type).flatMap { descriptions[$0] }
	}

	/// Written by `Tools/php-manual.py`, with its license beside.
	private static let descriptions = Bundle.main.url(forResource: "descriptions", withExtension: "txt", subdirectory: "PHPManual")
		.flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }.map(PHPManualDescriptions.init)

	private static func name(of symbol: PHPSymbol, in type: PHPSymbol?) -> String? {
		let page: String
		switch symbol.kind {
		case .function: page = "function." + slug(symbol.name)
		case .constant: return nil
		case .classType, .interfaceType, .traitType, .enumType: page = self.page(of: symbol)
		case .method, .property, .classConstant, .enumCase:
			guard let type else { return nil }
			let name = symbol.name.lowercased(), owner = slug(type.name)
			switch symbol.kind {
			case .property: page = self.page(of: type) + "#\(owner).props.\(slug(name))"
			case .classConstant: page = self.page(of: type) + "#\(owner).constants.\(slug(name))"
			case .enumCase: page = self.page(of: type)
			default:
				if type.kind == .enumType || name.hasPrefix("__") && !magic.contains(name) {
					page = self.page(of: type)
				} else {
					page = (dates.contains(owner) && dateMethods.contains(name) ? "datetime" : owner) + "." + slug(String(name.drop { $0 == "_" }))
				}
			}
		}
		return page.contains("xdebug") ? nil : page
	}

	private static func page(of type: PHPSymbol) -> String { (type.kind == .enumType ? "enum." : "class.") + slug(type.name) }

	private static func slug(_ name: String) -> String {
		String(name.lowercased().map { $0 == "\\" || $0 == "_" ? "-" : $0 })
	}
}
