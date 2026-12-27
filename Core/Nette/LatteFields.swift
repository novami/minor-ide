/// Finds everything that names a field of a form: where PHP makes it, gives it a value and reads it, the templates that show it,
/// and the property of a class that Nette fills with the values.
nonisolated final class LatteFields {
	typealias Place = LatteNavigation.Target

	/// The field in one form of one presenter or control.
	private struct Slot {
		var places: Set<Place> = []
		/// Where the same name may be something else.
		var loose: Set<Place> = []
		var whole: [Place] = []
		var classes: Set<String> = []
		/// Where fields get names that are not written out.
		var unnamed: [Place] = []
		/// The other fields beside it.
		var taken: Set<String> = []
		var isMade = false
	}

	struct Key: Hashable {
		let owner: String
		/// `signInForm`
		let form: String
		var container: String?
	}

	struct Form {
		let fields: [LatteForm.Field]
		let texts: [String: [Place]]
		let uses: LatteFieldUses
	}

	/// A place in a template with the forms it may belong to.
	private struct Mention {
		let place: Place
		let keys: Set<Key>
		let isSure: Bool
	}

	private static let maxMethods = 300

	let name: String
	private let start: Place
	private let owners: LatteOwners
	private let pages: LattePages
	private let bytes: [UInt8]
	private var navigation: LatteNavigation { owners.navigation }
	private var forms: [Key: Form?] = [:]
	/// Files that build or read forms and have the name.
	private lazy var naming = Set(navigation.files.filter { path in
		path.hasSuffix(".php") && navigation.read(path).map { PHPUsages.contains($0, bytes) && PHPUsages.contains($0, Array("Form".utf8)) } == true
	})
	/// Whether any of them could be what a presenter takes its forms from.
	private lazy var hasFactory = naming.contains { !$0.hasSuffix("Presenter.php") }
	private var slots: [Key: Slot] = [:]
	/// The property asked about, when it is one.
	private var property: Place?

	/// Nil when the place cannot be a field.
	init?(at offset: Int, source: [UInt8], path: String, owners: LatteOwners, pages: LattePages = LattePages()) {
		var word = offset..<offset
		while word.lowerBound > 0, PHPCompletion.isWord(source[word.lowerBound - 1]) { word = word.lowerBound - 1..<word.upperBound }
		while word.upperBound < source.count, PHPCompletion.isWord(source[word.upperBound]) { word = word.lowerBound..<word.upperBound + 1 }
		if word.isEmpty, offset < source.count, source[offset] == UInt8(ascii: "$") {
			word = offset + 1..<offset + 1
			while word.upperBound < source.count, PHPCompletion.isWord(source[word.upperBound]) { word = word.lowerBound..<word.upperBound + 1 }
		}
		guard !word.isEmpty, word.lowerBound > 0 else { return nil }
		name = String(decoding: source[word], as: UTF8.self)
		bytes = Array(source[word])
		start = Place(path, word)
		self.owners = owners
		self.pages = pages
		if path.hasSuffix(".latte") { return }
		// In quotes, after `->` or a property.
		guard path.hasSuffix(".php"), "'\">$".utf8.contains(source[word.lowerBound - 1]) else { return nil }
		if source[word.lowerBound - 1] == UInt8(ascii: "'") || source[word.lowerBound - 1] == UInt8(ascii: "\"") { return }
		guard var finder = owners.finder(path) else { return nil }
		if let found = finder.find(at: word.lowerBound).first {
			guard found.symbol.kind == .property, navigation.files.contains(found.path) else { return nil }
			property = Place(found.path, Self.range(of: found.symbol))
		} else if source[word.lowerBound - 1] == UInt8(ascii: "$") {
			return nil
		}
	}

	// MARK: Answers

	/// Nil when no form has the field.
	func rename() throws -> LatteRename? {
		let used = start.path.hasSuffix(".latte") ? mentions(in: start.path).first { $0.place == start } : nil
		if start.path.hasSuffix(".latte"), used == nil { return nil }
		// A property of a class that no form names is one like any other.
		if property != nil, !naming.contains(where: { path in ["'", "\""].contains { quote in navigation.read(path).map { PHPUsages.contains($0, Array((quote + name + quote).utf8)) } == true } }),
		   !navigation.files.contains(where: { $0.hasSuffix(".latte") && navigation.read($0).map { PHPUsages.contains($0, bytes) } == true }) { return nil }
		readForms()
		let mentions = navigation.files.filter { $0.hasSuffix(".latte") }.sorted().flatMap(self.mentions)
		var keys = used?.keys ?? []
		if let property {
			keys = Set(slots.filter { self.properties($0.key, $0.value).contains(property) }.keys)
		} else if used == nil {
			keys = Set(slots.filter { $0.value.places.contains(start) }.keys)
		}
		guard !keys.isEmpty else { return nil }
		let found = component(keys, mentions)

		var result = LatteRename(.field, name), whole: [Place] = []
		for (key, slot) in slots where found.contains(key) {
			for place in slot.places { result.add(place.range, in: place.path) }
			for place in slot.loose { result.add(possible: place.range, in: place.path, .elsewhere) }
			whole += slot.whole
			result.taken.formUnion(slot.taken)
			if !slot.isMade {
				for place in slot.unnamed { result.add(possible: place.range, in: place.path, .runTime) }
				if slot.unnamed.isEmpty { result.hidden = 1 }
			}
		}
		for mention in mentions where !mention.keys.isDisjoint(with: found) {
			if mention.isSure || mention.place == start { result.add(mention.place.range, in: mention.place.path) } else { result.add(possible: mention.place.range, in: mention.place.path, .elsewhere) }
		}
		for place in Set(found.flatMap { key in slots[key].map { properties(key, $0) } ?? [] }).sorted(by: { ($0.path, $0.range.lowerBound) < ($1.path, $1.range.lowerBound) }) {
			try add(property: place, to: &result)
		}
		readPages(found, into: &result)
		for place in whole { result.add(possible: place.range, in: place.path, .values) }
		result.taken.remove(name)
		result.arrangePossible()
		return result
	}

	/// The places that have the name, in the order of the files.
	func usages() -> [PHPUsages.Usage] {
		guard let found = try? rename() else { return [] }
		let all = found.places.flatMap { path, ranges in ranges.map { PHPUsages.Usage(path: path, range: $0) } }
			+ found.possible.filter { $0.reason != .values }.map { PHPUsages.Usage(path: $0.path, range: $0.range) }
		return all.sorted { ($0.path, $0.range.lowerBound) < ($1.path, $1.range.lowerBound) }
	}

	// MARK: Code

	private static func range(of symbol: PHPSymbol) -> Range<Int> { Int(symbol.nameRange.lowerBound)..<Int(symbol.nameRange.upperBound) }

	/// Every form of the project that has or may have the field.
	private func readForms() {
		let needle = Array("createComponent".utf8)
		for path in navigation.files.sorted() where path.hasSuffix(".php") {
			guard let source = navigation.read(path), PHPUsages.contains(source, needle) || path.hasSuffix("Presenter.php") else { continue }
			let classes = owners.classes(in: path)
			guard hasFactory || classes.contains(where: { naming.contains($0.path) }) else { continue }
			for type in classes {
				for method in type.symbol.members where method.kind == .method { if let component = Self.component(of: method.name) { _ = form(component, of: path) } }
			}
		}
	}

	private static func component(of method: String) -> String? {
		guard method.hasPrefix("createComponent"), method.count > "createComponent".count else { return nil }
		let name = method.dropFirst("createComponent".count)
		return name.prefix(1).lowercased() + name.dropFirst()
	}

	private func form(_ name: String, of owner: String) -> Form? {
		let key = Key(owner: owner, form: name)
		if let known = forms[key] { return known }
		let form = owners.form(key)
		forms[key] = .some(form)
		if let form { add(form, key) }
		return form
	}

	static func read(_ key: Key, _ owners: LatteOwners) -> Form? {
		let classes = owners.classes(in: key.owner)
		guard let (at, method) = classes.enumerated().lazy.compactMap({ at, type in type.symbol.members.first { $0.kind == .method && component(of: $0.name) == key.form }.map { (at, $0) } }).first,
		      method.type.isEmpty || method.type.classes.contains(where: { $0.hasSuffix("Form") }) else { return nil }
		let type = classes[at], name = Array(key.form.dropFirst().utf8)
		// Presenters that say nothing about an inherited form have the same one.
		if at > 0, type.path != key.owner, !classes[..<at].contains(where: { owners.navigation.read($0.path).map { PHPUsages.contains($0, name) } != false }) {
			return owners.form(Key(owner: type.path, form: key.form))
		}
		var reader = LatteFormReader(owners: owners, left: maxMethods, uses: LatteFieldUses(component: key.form, classes: classes))
		reader.read(method, in: type.path)
		guard !reader.fields.isEmpty || !method.type.isEmpty else { return nil }
		reader.readApart()
		return reader.uses.map { Form(fields: reader.fields, texts: reader.texts, uses: $0) }
	}

	private func add(_ form: Form, _ whole: Key) {
		let own = form.fields.filter { $0.name == name }
		for field in own {
			change(Key(owner: whole.owner, form: whole.form, container: field.container), form) {
				$0.isMade = true
				$0.places.insert(field.target)
			}
		}
		// A name in a list that the fields are made from.
		if own.isEmpty, let texts = form.texts[name] { change(whole, form) { $0.loose.formUnion(texts) } }
		for mention in form.uses.mentions where mention.name == name {
			change(Key(owner: whole.owner, form: whole.form, container: mention.container), form) {
				if mention.isSure { $0.places.insert(mention.place) } else { $0.loose.insert(mention.place) }
			}
		}
	}

	private func change(_ key: Key, _ form: Form, _ body: (inout Slot) -> Void = { _ in }) {
		var slot = slots[key] ?? Slot(whole: form.uses.whole, classes: form.uses.mapped, unnamed: form.uses.unnamed, taken: Set(form.fields.filter { $0.container == key.container }.map(\.name)))
		body(&slot)
		slots[key] = slot
	}

	/// The properties of the name in the classes of the values.
	private func properties(_ key: Key, _ slot: Slot) -> Set<Place> {
		guard !slot.classes.isEmpty, key.container == nil, var finder = owners.finder(key.owner) else { return [] }
		return Set(slot.classes.flatMap { finder.search(name, [.property], in: finder.lookup([$0])) }.map { Place($0.path, Self.range(of: $0.symbol)) })
	}

	private func add(property place: Place, to result: inout LatteRename) throws {
		let start = Int32(place.range.lowerBound)
		guard result.places[place.path]?.contains(where: { $0.lowerBound == start }) != true, let source = navigation.read(place.path) else { return }
		let renamed = try PHPRename.prepare(at: place.range.lowerBound, source: source, path: place.path, index: navigation.index, files: navigation.files.sorted(), read: navigation.read)
		for (path, ranges) in renamed.places { for range in ranges { result.add(Int(range.lowerBound)..<Int(range.upperBound), in: path) } }
		for place in renamed.possible { result.add(possible: Int(place.range.lowerBound)..<Int(place.range.upperBound), in: place.path, place.reason) }
		result.hidden += renamed.hidden
		result.methods.append(renamed)
	}

	// MARK: Templates

	private func mentions(in path: String) -> [Mention] {
		guard let source = navigation.read(path), PHPUsages.contains(source, bytes), let template = owners.template(path)?.template else { return [] }
		var places = LatteForms.references(in: template, source).filter { $0.name == name && ($0.kind == .field || $0.kind == .container) }.map { ($0.range, $0.range.lowerBound) }
		// `$form['email']` and `$form[email]`
		for access in LattePages.places(of: Array("$form[".utf8), in: source) {
			let inner = source[access.upperBound...].prefix { $0 != UInt8(ascii: "]") }
			if let word = LatteNavigation.words(inner).first, word.text == name { places.append((word.range, access.lowerBound)) }
		}
		guard !places.isEmpty else { return [] }
		let scopes = LatteForms.scopes(of: template, source), found = owners.owners(of: path), reader = LatteForms(owners: owners)
		return places.compactMap { range, offset in
			let place = LatteForms.place(offset, in: scopes), named = reader.names(at: place, path: path, found: found)
			let isAccess = range.lowerBound != offset
			var keys: Set<Key> = [], isExact = true
			for owner in found.owners {
				for form in named.names.map({ $0.prefix(1).lowercased() + $0.dropFirst() }) {
					guard let read = self.form(form, of: owner.path) else { continue }
					let key = Key(owner: owner.path, form: form, container: isAccess ? nil : place.container)
					let own = Set(read.fields.filter { $0.name == name }.map(\.container))
					if own.isEmpty || own.contains(key.container) {
						keys.insert(key)
						change(key, read)
					} else {
						// Containers may be made in ways that are not read.
						isExact = false
						for container in own { keys.insert(Key(owner: owner.path, form: form, container: container)) }
					}
				}
			}
			return keys.isEmpty ? nil : Mention(place: Place(path, range), keys: keys, isSure: isExact && !named.isGuess && !found.isShared)
		}
	}

	/// Forms that share code, a template or a class change together.
	private func component(_ keys: Set<Key>, _ mentions: [Mention]) -> Set<Key> {
		var found = keys, count = -1
		let properties = Dictionary(uniqueKeysWithValues: slots.map { ($0.key, self.properties($0.key, $0.value)) })
		while count != found.count {
			count = found.count
			let places = Set(found.flatMap { slots[$0]?.places ?? [] }), held = Set(found.flatMap { properties[$0] ?? [] })
			for (key, slot) in slots where !found.contains(key) && (!slot.places.isDisjoint(with: places) || properties[key]?.isDisjoint(with: held) == false) { found.insert(key) }
			for mention in mentions where mention.isSure && !mention.keys.isDisjoint(with: found) { found.formUnion(mention.keys) }
		}
		return found
	}

	/// `frm-signInForm-email`, and `[name=email]` of scripts and styles.
	private func readPages(_ found: Set<Key>, into result: inout LatteRename) {
		func isName(_ byte: UInt8) -> Bool { PHPCompletion.isWord(byte) || byte == UInt8(ascii: "-") }
		let ids = Set(found.map { "frm-" + $0.form + ($0.container.map { "-" + $0 } ?? "") + "-" + name })
		func read(_ path: String, _ source: [UInt8]) {
			guard PHPUsages.contains(source, bytes) else { return }
			for id in PHPUsages.contains(source, Array("frm-".utf8)) ? ids : [] {
				for place in LattePages.places(of: Array(id.utf8), in: source) where place.upperBound == source.count || !PHPCompletion.isWord(source[place.upperBound]) {
					guard place.lowerBound == 0 || !isName(source[place.lowerBound - 1]), LattePages.isWritten(place, in: source) else { continue }
					result.add(possible: place.upperBound - bytes.count..<place.upperBound, in: path, .form)
				}
			}
			for quote in PHPUsages.contains(source, Array("[name=".utf8)) ? ["", "\"", "'"] : [] {
				for place in LattePages.places(of: Array(("[name=" + quote + name + quote + "]").utf8), in: source) where LattePages.isWritten(place, in: source) {
					let end = place.upperBound - 1 - quote.utf8.count
					result.add(possible: end - bytes.count..<end, in: path, .text)
				}
			}
		}
		for path in navigation.files.sorted() where path.hasSuffix(".latte") || path.hasSuffix(".php") { if let source = navigation.read(path) { read(path, source) } }
		for path in pages.files { if let source = pages.read(path) { read(path, source) } }
	}
}
