import Foundation

/// What names a presenter without its class: links `Product:show`, `'presenter' => 'Product'` of routes, resources of permissions,
/// addresses and the templates that Nette finds by the name. It changes with the class.
nonisolated struct LattePresenter: Sendable {
	private static let ending = "Presenter"

	/// `Product` of `ProductPresenter`
	let name: String
	private(set) var places: [String: [Range<Int32>]] = [:]
	private(set) var possible: [PossiblePlace] = []
	/// The folders `templates/Product` and files `templates/Product.show.latte`.
	private(set) var templates: [String] = []
	/// Whether the presenter is in a folder of the same name, by which Nette may look for it.
	let isInOwnFolder: Bool

	/// The name in the class of a presenter, nil for another class.
	static func name(of type: String) -> String? {
		type.hasSuffix(ending) && type != ending ? String(type.dropLast(ending.count)) : nil
	}

	/// Nil when the file is not one of a presenter that has pages.
	init?(_ path: String, owners: LatteOwners, pages: LattePages) {
		let navigation = owners.navigation, file = LatteNavigation.name(path)
		guard file.hasSuffix(".php"), let name = Self.name(of: String(file.dropLast(".php".count))),
		      let type = navigation.index.symbols(in: path).first(where: { $0.kind == .classType && PHPDefinition.short($0.name) == name + Self.ending }), !type.modifiers.contains(.abstract) else { return nil }
		self.name = name
		isInOwnFolder = LatteNavigation.name(LatteNavigation.folder(path)) == name
		var found: Set<String> = []
		for template in navigation.templates(of: path, action: nil) {
			let folder = LatteNavigation.folder(template)
			if LatteNavigation.name(folder) == "templates" {
				if LatteNavigation.name(template).hasPrefix(name + ".") { found.insert(template) }
			} else if LatteNavigation.name(folder) == name, folder != LatteNavigation.folder(path) {
				found.insert(folder)
			}
		}
		templates = found.sorted()
		let written = Array(name.utf8), address = Array(("/" + LatteRename.address(name)).utf8)
		for file in navigation.files.sorted() {
			guard let source = navigation.read(file) else { continue }
			if PHPUsages.contains(source, written) { read(source, file, path, owners) }
			read(address, in: source, file)
		}
		for file in pages.files { if let source = pages.read(file) { read(address, in: source, file) } }
		possible.sort { ($0.path, $0.range.lowerBound) < ($1.path, $1.range.lowerBound) }
	}

	/// Where the templates go with another name of the presenter.
	func target(of template: String, for new: String) -> String {
		let folder = LatteNavigation.folder(template), rest = LatteNavigation.name(template).dropFirst(name.count)
		return (folder.isEmpty ? "" : folder + "/") + new + rest
	}

	static func text(_ new: String, _ reason: PossiblePlace.Reason?) -> String { reason == .address ? LatteRename.address(new) : new }

	// MARK: Reading

	static func isQuote(_ at: Int, _ source: [UInt8]) -> Bool { source.indices.contains(at) && (source[at] == UInt8(ascii: "'") || source[at] == UInt8(ascii: "\"")) }

	/// What is a link whatever it says, and in PHP the strings.
	static func texts(in file: String, _ source: [UInt8], _ owners: LatteOwners) -> (links: [Range<Int>], strings: [Range<Int>]?) {
		if file.hasSuffix(".latte") { return (owners.template(file).map { LatteActions.links(in: $0.template, source).map(\.range) } ?? [], nil) }
		guard !PHPReading.isNEON(file) else { return ([], nil) }
		guard let finder = owners.finder(file) else { return ([], []) }
		let tree = finder.tree
		func range(_ node: Int) -> Range<Int> { Int(tree.tokens[Int(tree.nodes[node].firstToken)].start)..<Int(tree.tokens[max(Int(tree.nodes[node].firstToken), Int(tree.nodes[node].endToken) - 1)].end) }
		return (LatteActions.calls(in: finder).flatMap { ($0.literals + $0.others).map(range) },
		        tree.nodes.indices.filter { [.literal, .interpolatedString].contains(tree.nodes[$0].kind) }.map(range))
	}

	private mutating func read(_ source: [UInt8], _ file: String, _ presenter: String, _ owners: LatteOwners) {
		let colon = UInt8(ascii: ":"), slash = UInt8(ascii: "/"), isNEON = PHPReading.isNEON(file), isTemplate = file.hasSuffix(".latte")
		// Most files name only a class so, which this tells before they are parsed.
		let written = LattePages.places(of: Array(name.utf8), in: source).filter { place in
			let next = place.upperBound < source.count ? source[place.upperBound] : 0, before = place.lowerBound > 0 ? source[place.lowerBound - 1] : 0
			if PHPCompletion.isWord(next) || PHPCompletion.isWord(before) || "\\$>-.".utf8.contains(before) || "\\-.(".utf8.contains(next) { return false }
			return isNEON || next == colon && (place.upperBound + 1 == source.count || source[place.upperBound + 1] != colon) || Self.isQuote(place.upperBound, source)
		}
		guard !written.isEmpty else { return }
		let (links, strings) = Self.texts(in: file, source, owners)
		for place in written {
			if let strings, !strings.contains(where: { $0.contains(place.lowerBound) }) { continue }
			var start = place.lowerBound, end = place.upperBound
			while start > 0, PHPCompletion.isWord(source[start - 1]) || source[start - 1] == colon { start -= 1 }
			while end < source.count, PHPCompletion.isWord(source[end]) || source[end] == colon || source[end] == UInt8(ascii: "!") { end += 1 }
			let text = String(decoding: source[start..<end], as: UTF8.self), isLink = place.upperBound < source.count && source[place.upperBound] == colon
			// `Product` alone stands for the presenter as `Product:` does. In `Product:Order:show` it is a module.
			guard let link = LatteNavigation.Link(.init(text: isLink ? text : text + ":", start: start, quoted: false)), link.presenterRange == place, link.presenter == name else { continue }
			let found = owners.navigation.presenters(named: name, modules: link.modules, from: file, absolute: link.isAbsolute), hits = found.count { $0.path == presenter }
			guard hits > 0 else { continue }
			let isOnly = hits == found.count, first = start > 1 && source[start - 1] == slash && source[start - 2] == slash ? start - 2 : start
			let isQuoted = Self.isQuote(first - 1, source), lead = String(decoding: source[max(0, first - 40)..<max(0, first - 1)], as: UTF8.self)
			let line = String(decoding: LattePages.line(around: place, in: source), as: UTF8.self)
			if isLink {
				if links.contains(where: { $0.contains(place.lowerBound) }) || isTemplate && isQuoted && LatteActions.linking.contains(where: { lead.hasSuffix($0 + "(") }) {
					add(place, in: file, isOnly ? nil : .elsewhere)
				} else if isQuoted || isNEON && end > place.upperBound + 1 {
					add(place, in: file, .text)
				}
			} else if isNEON || isQuoted && Self.isQuote(end, source) {
				if strings != nil, isOnly, lead.contains(#/["']presenter["']\s*=>\s*$/#) {
					add(place, in: file, nil)
				} else if line.contains(#/(?i)presenter|resource|allow|deny|getName/#) {
					add(place, in: file, .text)
				}
			}
		}
	}

	/// `/product/show` from the start of an address.
	private mutating func read(_ address: [UInt8], in source: [UInt8], _ file: String) {
		for place in LattePages.places(of: address, in: source) {
			if place.lowerBound > 0, !"'\"`(= ".utf8.contains(source[place.lowerBound - 1]) { continue }
			guard place.upperBound < source.count, "/'\"`?#".utf8.contains(source[place.upperBound]), LattePages.isWritten(place, in: source) else { continue }
			add(place.lowerBound + 1..<place.upperBound, in: file, .address)
		}
	}

	/// Certain without a reason.
	private mutating func add(_ range: Range<Int>, in file: String, _ reason: PossiblePlace.Reason?) {
		let range = Int32(range.lowerBound)..<Int32(range.upperBound)
		if let reason { possible.append(PossiblePlace(path: file, range: range, reason: reason)) } else { places[file, default: []].append(range) }
	}
}
