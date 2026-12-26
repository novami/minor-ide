import Foundation

/// Links, routes and other names of presenters that change when a class of a presenter gets another namespace and so another module:
/// `Admin:Product:show`. A link without `:` at the start begins in the module of its presenter, so also links in what moves may change.
nonisolated struct LatteModules: Sendable {
	struct Plan: Sendable {
		var edits: [String: [PHPMoveClass.Edit]] = [:]
		var possible: [PossibleChange] = []
		/// What the edits replace, lowercase.
		var replaced: Set<String> = []
		/// Whether the settings no longer lead to a presenter.
		var isLost = false
		/// Whether presenters move and the settings are not known.
		var isUnread = false
	}

	private struct Place: Sendable {
		let file: String
		let start: Int
		/// `Admin:Product`
		let written: String
		let isAbsolute: Bool
		/// Presenters it may be asked from, empty when they are not known.
		var from: [String] = []
		/// Nil for what is certain.
		let reason: PossiblePlace.Reason?
		/// `'presenter' => 'Admin:Product'`, which is always whole.
		var isName = false
	}

	private let mapping: PresenterMapping
	/// The settings are in PHP, so no module is known.
	private let isUnread: Bool
	/// The classes of presenters by their files, and the files by the names Nette knows.
	private var types: [String: String] = [:]
	private var files: [String: String] = [:]
	private var places: [Place] = []
	/// Names of modules alone.
	private var modules: [Place] = []

	var paths: Set<String> { Set((places + modules).map(\.file)) }

	/// Nil when there is no presenter among the `moved` files that Nette finds by its settings, unless these are not known.
	init?(moved: Set<String>, owners: LatteOwners) {
		let navigation = owners.navigation, isPresenter = { (path: String) in path.hasSuffix("Presenter.php") }
		guard moved.contains(where: isPresenter) else { return nil }
		guard let settings = PresenterMapping(navigation) else {
			(mapping, isUnread) = (PresenterMapping(neon: []), true)
			return
		}
		(mapping, isUnread) = (settings, false)
		let own = navigation.files.sorted()
		for path in own where isPresenter(path) {
			guard let type = navigation.index.symbols(in: path).first(where: { $0.kind == .classType && LatteNavigation.name(path) == PHPDefinition.short($0.name) + ".php" }), !type.modifiers.contains(.abstract) else { continue }
			types[path] = type.name
			if let name = mapping.name(of: type.name) { files[name] = path }
		}
		let names = files.filter { moved.contains($0.value) }.keys
		guard !names.isEmpty else { return nil }

		/// The presenters that a parent or trait is a part of.
		var users: [String: [String]] = [:]
		for path in types.keys.sorted() { for item in owners.classes(in: path) where users[item.path]?.contains(path) != true { users[item.path, default: []].append(path) } }
		let leads = Set(names.map(PresenterMapping.module)).subtracting([""]), words = Set((names.map { String($0.split(separator: ":").last ?? "") } + leads).map { Array($0.utf8) })
		for path in own {
			guard let source = navigation.read(path) else { continue }
			let isNamed = PHPReading.isNEON(path) || Self.isWritten(words, in: source)
			if path.hasSuffix(".php") {
				let from = users[path] ?? []
				if isNamed || from.contains(where: moved.contains) { read(source, path, from, owners, leads) }
			} else if path.hasSuffix(".latte") {
				let from = Array(Set(owners.owners(of: path).owners.map(\.path).filter { types[$0] != nil })).sorted()
				if isNamed || from.contains(where: moved.contains) { read(source, path, from, owners, leads) }
			} else {
				read(source, path, [], owners, leads)
			}
		}
	}

	/// Whether one of the words is there as a part of a link or ends a quoted text. Most files name only a class or namespace so.
	private static func isWritten(_ words: Set<[UInt8]>, in source: [UInt8]) -> Bool {
		let lengths = Set(words.map(\.count))
		return source.withUnsafeBufferPointer { bytes in
			var start = 0
			for at in bytes.indices where !PHPCompletion.isWord(bytes[at]) {
				defer { start = at + 1 }
				guard at > start, lengths.contains(at - start) else { continue }
				let isLink = bytes[at] == UInt8(ascii: ":") && (at + 1 == bytes.count || bytes[at + 1] != bytes[at])
				if isLink || bytes[at] == UInt8(ascii: "'") || bytes[at] == UInt8(ascii: "\""), words.contains(Array(bytes[start..<at])) { return true }
			}
			return false
		}
	}

	private mutating func read(_ source: [UInt8], _ file: String, _ from: [String], _ owners: LatteOwners, _ leads: Set<String>) {
		let isTemplate = file.hasSuffix(".latte"), (links, strings) = LattePresenter.texts(in: file, source, owners)
		/// The texts that may be a link, with what is known of them.
		var texts: [(range: Range<Int>, isLink: Bool)] = []
		if let strings {
			texts = strings.filter { $0.count > 2 }.map { range in (range.lowerBound + 1..<range.upperBound - 1, links.contains { $0.contains(range.lowerBound) }) }
		} else if isTemplate {
			texts = links.map { ($0, true) }
			for at in source.indices.dropLast() where LattePresenter.isQuote(at, source) && !links.contains(where: { $0.contains(at + 1) }) {
				guard let end = source[(at + 1)...].firstIndex(of: source[at]), end - at < 200 else { continue }
				let lead = String(decoding: source[max(0, at - 20)..<at], as: UTF8.self)
				texts.append((at + 1..<end, LatteActions.linking.contains { lead.hasSuffix($0 + "(") }))
			}
		} else {
			texts = NEONParser.tokens(of: source).filter { [.literal, .string].contains($0.kind) }.map { token in
				(token.kind == .string ? token.range.lowerBound + 1..<max(token.range.lowerBound + 1, token.range.upperBound - 1) : token.range, false)
			}
		}
		for (range, isLink) in texts where !range.isEmpty {
			let text = String(decoding: source[range], as: UTF8.self)
			guard let match = text.prefixMatch(of: /(\/\/)?(:)?([A-Za-z]\w*(?::[A-Za-z]\w*)*)(:)?/) else { continue }
			let start = range.lowerBound + (match.1 == nil ? 0 : 2), isAbsolute = match.2 != nil, whole = String(match.3), isWhole = match.range.upperBound == text.endIndex
			if isLink {
				// The last part is the action, unless `:` follows.
				let name = match.4 == nil ? PresenterMapping.module(of: whole) : whole
				if !name.isEmpty { places.append(Place(file: file, start: start, written: name, isAbsolute: isAbsolute, from: from, reason: nil)) }
				continue
			}
			let before = String(decoding: source[max(0, range.lowerBound - 40)..<max(0, range.lowerBound - 1)], as: UTF8.self)
			let line = String(decoding: LattePages.line(around: range, in: source), as: UTF8.self)
			if isWhole, match.1 == nil, match.4 == nil, !isAbsolute, files[whole] != nil {
				if strings != nil, before.contains(#/["']presenter["']\s*=>\s*$/#) {
					places.append(Place(file: file, start: start, written: whole, isAbsolute: false, reason: nil, isName: true))
					continue
				}
				if whole.contains(":") || line.contains(#/(?i)presenter|resource|allow|deny|getName/#) {
					places.append(Place(file: file, start: start, written: whole, isAbsolute: false, reason: .text))
					continue
				}
			}
			let name = match.4 == nil ? PresenterMapping.module(of: whole) : whole
			if !name.isEmpty, files[name] != nil {
				places.append(Place(file: file, start: start, written: name, isAbsolute: isAbsolute, reason: .text))
			} else if isWhole, match.1 == nil, match.2 == nil, match.4 == nil, leads.contains(whole), line.contains(#/(?i)module|RouteList/#) {
				modules.append(Place(file: file, start: start, written: whole, isAbsolute: false, reason: .text))
			}
		}
	}

	// MARK: Change

	/// `renames` are the new names of classes by the old ones in lowercase.
	func plan(_ renames: [String: String]) -> Plan {
		var plan = Plan(), names: [String: String] = [:]
		plan.isUnread = isUnread && renames.contains { $0.key.hasSuffix("presenter") && $0.key != $0.value.lowercased() }
		for (path, type) in types { names[path] = mapping.name(of: renames[type.lowercased()] ?? type) }
		plan.isLost = files.values.contains { names[$0] == nil }
		/// The text for a link asked from the presenter, nil when it leads nowhere.
		func text(_ place: Place, from presenter: String?) -> String? {
			let old = presenter.map { path in types[path].flatMap(mapping.name).map(PresenterMapping.module) } ?? ""
			guard let old else { return nil }
			let base = place.isAbsolute || old.isEmpty ? "" : old + ":"
			guard let target = files[base + place.written], let name = names[target] else { return nil }
			if place.isAbsolute { return ":" + name }
			guard let presenter else { return name }
			guard let own = names[presenter].map(PresenterMapping.module) else { return nil }
			return own.isEmpty ? name : name.hasPrefix(own + ":") ? String(name.dropFirst(own.count + 1)) : ":" + name
		}
		for place in places {
			let written = (place.isAbsolute ? ":" : "") + place.written, start = Int32(place.start), range = start..<start + Int32(written.utf8.count)
			let isRoot = place.isAbsolute || place.reason != nil
			let found = isRoot || place.from.isEmpty ? [text(place, from: nil)] : place.from.map { text(place, from: $0) }
			guard let new = found.compactMap(\.self).first(where: { $0 != written }) else { continue }
			// A component or another class may ask from any presenter.
			if place.reason == nil, Set(found).count == 1, place.isName || place.isAbsolute || !place.from.isEmpty {
				plan.edits[place.file, default: []].append(.init(range: range, text: new))
				plan.replaced.insert(written.lowercased())
			} else {
				plan.possible.append(PossibleChange(place: PossiblePlace(path: place.file, range: range, reason: place.reason ?? .elsewhere), text: new))
			}
		}
		for place in modules {
			let own = files.filter { PresenterMapping.module(of: $0.key) == place.written }.map { names[$0.value].map(PresenterMapping.module) }
			guard Set(own).count == 1, let new = own.first.flatMap(\.self), new != place.written, !new.isEmpty else { continue }
			let start = Int32(place.start)
			plan.possible.append(PossibleChange(place: PossiblePlace(path: place.file, range: start..<start + Int32(place.written.utf8.count), reason: .text), text: new))
		}
		return plan
	}
}
