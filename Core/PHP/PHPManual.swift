import Foundation

/// Pages of the official PHP manual. php.net chooses the language by the browser, and offers
/// similar names where a page is missing.
nonisolated enum PHPManual {
	/// Described with the interface they come from, on the pages of `DateTime`.
	private static let dates: Set<String> = ["datetimeimmutable", "datetimeinterface"]
	private static let dateMethods: Set<String> = ["format", "diff", "getoffset", "gettimestamp", "gettimezone", "getmicrosecond"]
	/// Other magic methods have no page.
	private static let magic: Set<String> = ["__construct", "__destruct", "__tostring", "__invoke", "__get", "__set", "__isset", "__unset", "__call"]

	/// The page of a built-in declaration. `types` are the types of its file, to find the one of a member.
	/// Nil for a constant, which has no page of its own, and for extensions the manual leaves out.
	static func page(of symbol: PHPSymbol, among types: [PHPSymbol]) -> URL? {
		let page: String
		switch symbol.kind {
		case .function: page = "function." + slug(symbol.name)
		case .constant: return nil
		case .classType, .interfaceType, .traitType, .enumType: page = self.page(of: symbol)
		case .method, .property, .classConstant, .enumCase:
			guard let type = types.first(where: { $0.range.contains(symbol.range.lowerBound) && $0.kind != .function && $0.kind != .constant }) else { return nil }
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
		guard !page.contains("xdebug") else { return nil }
		return URL(string: "https://www.php.net/" + page)
	}

	private static func page(of type: PHPSymbol) -> String { (type.kind == .enumType ? "enum." : "class.") + slug(type.name) }

	private static func slug(_ name: String) -> String {
		String(name.lowercased().map { $0 == "\\" || $0 == "_" ? "-" : $0 })
	}
}
