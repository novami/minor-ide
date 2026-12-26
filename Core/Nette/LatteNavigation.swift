import Foundation

/// Where the names of a Latte template lead: included files and blocks, links to presenter
/// actions and signals, and the way between a presenter and its templates, by the
/// directory conventions of Nette. Paths are relative to the project.
nonisolated struct LatteNavigation {
	/// A place in a file. Empty at the start of a whole file.
	struct Target: Hashable {
		let path: String
		let range: Range<Int>

		init(_ path: String, _ range: Range<Int> = 0..<0) {
			self.path = path
			self.range = range
		}
	}

	/// The project's own files, templates and PHP.
	let files: Set<String>
	let index: PHPIndex
	/// A file's current text.
	let read: (String) -> [UInt8]?

	// MARK: From a template

	/// What the tag or `n:href` at the byte `offset` of the template `path` refers to.
	func definitions(at offset: Int, source: [UInt8], path: String) -> [Target] {
		let template = LatteTemplate(source: source)
		if let link = template.attributes.first(where: { $0.name == "href" && $0.value.lowerBound <= offset && offset <= $0.value.upperBound }) {
			return destination(Self.words(source[link.value]), from: path)
		}
		guard let tag = template.tags.first(where: { $0.range.contains(offset) }), !tag.closing else { return [] }
		if ["link", "plink", "ifCurrent"].contains(tag.name) { return destination(Self.words(source[tag.arguments]), from: path) }
		// What follows the names are values.
		guard let inclusion = LatteBlocks.inclusion(tag, source), offset <= max(inclusion.block?.range.upperBound ?? 0, inclusion.file?.range.upperBound ?? 0) else { return [] }
		let file = inclusion.file.flatMap { self.file($0.text, from: path) }
		guard let block = inclusion.block, inclusion.file.map({ offset < $0.start }) != false else { return file.map { [Target($0)] } ?? [] }
		if inclusion.file != nil || inclusion.isDynamic {
			return file.map { LatteBlocks(navigation: self).definitions(of: block.text, in: $0, source: nil) } ?? []
		}
		return LatteBlocks(navigation: self).definitions(of: block.text, in: path, source: source)
	}

	/// A file as written in a template of `path`.
	func file(_ written: String, from path: String) -> String? {
		place(of: written, from: path).flatMap { files.contains($0) ? $0 : nil }
	}

	/// Where a file written in a template of `path` would be, nil outside of the project.
	func place(of written: String, from path: String) -> String? {
		written.hasPrefix("/") || written.contains(":") ? nil : Self.join(Self.folder(path), written)
	}

	// MARK: Links

	/// `Module:Presenter:action`, `action`, `signal!` or `this` as written.
	struct Link {
		let modules: [String]
		/// Nil for the own one.
		let presenter: String?
		/// Empty when left out, as in `Product:`.
		let action: String
		let isSignal: Bool
		let isAbsolute: Bool
		/// Without the marks of a signal and an absolute address.
		let text: String
		/// With the mark of a signal.
		let range: Range<Int>
		let actionRange: Range<Int>
		var presenterRange: Range<Int>? { presenter.map { actionRange.lowerBound - 1 - $0.utf8.count..<actionRange.lowerBound - 1 } }

		/// Nil for what only the running template knows, and for links into components.
		init?(_ word: Word) {
			var text = word.text, start = word.start
			if text.hasPrefix("//") {
				text.removeFirst(2)
				start += 2
			}
			text = String(text.prefix { $0 != "#" && $0 != "?" })
			guard !text.isEmpty, !text.contains(where: { "$-{".contains($0) }) else { return nil }
			range = start..<start + text.utf8.count
			isSignal = text.hasSuffix("!")
			if isSignal { text.removeLast() }
			isAbsolute = text.hasPrefix(":")
			self.text = text
			var parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
			if isAbsolute { parts.removeFirst() }
			guard let action = parts.popLast() else { return nil }
			self.action = action
			actionRange = start + text.utf8.count - action.utf8.count..<start + text.utf8.count
			presenter = parts.popLast()
			modules = parts
		}
	}

	private func destination(_ words: [Word], from path: String) -> [Target] {
		words.first.flatMap(Link.init).map { targets(of: $0, from: path) } ?? []
	}

	/// Where a link in the file `path` leads.
	func targets(of link: Link, from path: String) -> [Target] {
		var action = link.action
		let isSignal = link.isSignal
		guard let presenter = link.presenter else {
			let owners = owners(of: path)
			if action == "this" {
				guard let current = owners.first?.action else { return [] }
				action = current
			}
			return owners.flatMap { owner in
				members(isSignal ? ["handle"] : ["action", "render"], action, of: types(in: owner.path),
				        otherwise: isSignal ? nil : (owner.path, action))
			}
		}
		if action.isEmpty { action = "default" }
		return presenters(named: presenter, modules: link.modules, from: path, absolute: link.isAbsolute).flatMap { declaration in
			members(isSignal ? ["handle"] : ["action", "render"], action, of: [declaration],
			        otherwise: isSignal ? nil : (declaration.path, action))
		}
	}

	/// The methods of the types or their parents. Without any, the action's template, and
	/// without that the types themselves.
	private func members(_ prefixes: [String], _ name: String, of types: [PHPIndex.Declaration],
	                     otherwise: (path: String, action: String?)?) -> [Target] {
		let found = methods(prefixes, name, of: types)
		if !found.isEmpty { return found }
		if let otherwise, let action = otherwise.action {
			let templates = templates(of: otherwise.path, action: action)
			if !templates.isEmpty { return templates.map { Target($0) } }
		}
		return types.map { Target($0.path, Self.range($0.symbol)) }
	}

	/// The methods called `prefix` + `name` of the first type that has any, looking at its traits and parents.
	private func methods(_ prefixes: [String], _ name: String, of types: [PHPIndex.Declaration]) -> [Target] {
		let wanted = Set(prefixes.map { ($0 + name).lowercased() })
		var queue = types, seen: Set<String> = [], next = 0
		var found: [Target] = []
		while next < queue.count, seen.count <= PHPDefinition.maxTypes {
			let type = queue[next]
			next += 1
			guard seen.insert(type.symbol.name.lowercased()).inserted else { continue }
			found = type.symbol.members.filter { $0.kind == .method && wanted.contains($0.name.lowercased()) }
				.map { Target(type.path, Self.range($0)) }
			if !found.isEmpty { break }
			for parent in type.symbol.traits + type.symbol.extends {
				queue += index.declarations(of: parent, in: .type)
			}
		}
		return found
	}

	/// Presenter classes called `name`, a relative link prefers the nearest ones.
	func presenters(named name: String, modules: [String], from path: String, absolute: Bool) -> [PHPIndex.Declaration] {
		let wanted = Array((name + "Presenter").utf8)
		let found = index.declarations(in: [.type], excluding: "") { $0.elementsEqual(wanted) }.filter { declaration in
			// The modules have to be namespaces of the class, in this order.
			var segments = declaration.symbol.name.split(separator: "\\").dropLast()
				.map { $0.hasSuffix("Module") && $0 != "Module" ? $0.dropLast(6) : $0[...] }[...]
			return modules.allSatisfy { module in
				guard let at = segments.firstIndex(where: { $0 == module }) else { return false }
				segments = segments[(at + 1)...]
				return true
			}
		}
		func shared(_ other: String) -> Int {
			zip(path.split(separator: "/"), other.split(separator: "/")).prefix { $0 == $1 }.count
		}
		let sorted = found.sorted { $0.path < $1.path }
		guard !absolute, let best = sorted.map({ shared($0.path) }).max() else { return sorted }
		return sorted.filter { shared($0.path) == best }
	}

	private func types(in path: String) -> [PHPIndex.Declaration] {
		index.symbols(in: path).filter { $0.kind == .classType }.map { PHPIndex.Declaration(path: path, symbol: $0) }
	}

	private static func range(_ symbol: PHPSymbol) -> Range<Int> {
		Int(symbol.nameRange.lowerBound)..<Int(symbol.nameRange.upperBound)
	}

	// MARK: Broken links

	/// The links of the template that lead to no presenter, action or signal. A link is judged only
	/// when it is written out: variables, components and templates that belong to no presenter are not.
	/// The index has to be complete, or the names of classes it lacks are reported.
	func brokenLinks(source: [UInt8], path: String) -> [PHPInspection] {
		let template = LatteTemplate(source: source)
		var links = template.attributes.filter { $0.name == "href" }.map { Self.words(source[$0.value]) }
		for tag in template.tags where !tag.closing && ["link", "plink", "ifCurrent"].contains(tag.name) {
			links.append(Self.words(source[tag.arguments]))
		}
		return links.compactMap { broken($0, from: path) }.sorted { $0.range.lowerBound < $1.range.lowerBound }
	}

	private func broken(_ words: [Word], from path: String) -> PHPInspection? {
		guard let link = words.first.flatMap(Link.init) else { return nil }
		let isSignal = link.isSignal, prefixes = isSignal ? ["handle"] : ["action", "render"]
		guard let presenter = link.presenter else {
			guard !link.action.isEmpty, link.action != "this" else { return nil }
			// A layout belongs to every presenter, so its links are not judged.
			let owners = owners(of: path).filter { $0.action != nil || $0.path.hasSuffix("Control.php") }
			let declarations = owners.flatMap { types(in: $0.path) }
			// A control has signals only.
			guard !owners.isEmpty, !declarations.isEmpty,
			      isSignal || owners.allSatisfy({ $0.path.hasSuffix("Presenter.php") }) else { return nil }
			return exists(link.action, prefixes, in: declarations, signal: isSignal) ? nil
				: PHPInspection(kind: isSignal ? .unknownSignal : .unknownAction, name: link.text, range: link.range)
		}
		let found = presenters(named: presenter, modules: link.modules, from: path, absolute: link.isAbsolute)
		guard !found.isEmpty else {
			return PHPInspection(kind: .unknownPresenter, name: (link.modules + [presenter]).joined(separator: ":"), range: link.range)
		}
		return exists(link.action.isEmpty ? "default" : link.action, prefixes, in: found, signal: isSignal) ? nil
			: PHPInspection(kind: isSignal ? .unknownSignal : .unknownAction, name: link.text, range: link.range)
	}

	/// A signal needs its `handle` method, an action its method or at least a template.
	private func exists(_ name: String, _ prefixes: [String], in types: [PHPIndex.Declaration], signal: Bool) -> Bool {
		!methods(prefixes, name, of: types).isEmpty
			|| !signal && types.contains { !templates(of: $0.path, action: name).isEmpty }
	}

	// MARK: Presenters and templates

	/// The presenter or control files a template belongs to, with the action it shows.
	func owners(of template: String) -> [(path: String, action: String?)] {
		let folder = Self.folder(template)
		let name = String(Self.name(template).dropLast(".latte".count))
		let action = name.hasPrefix("@") ? nil : name
		func existing(_ candidates: [(String?, String?)]) -> [(path: String, action: String?)] {
			candidates.compactMap { path, action in
				path.flatMap { files.contains($0) ? ($0, action) : nil }
			}
		}
		// A control next to its template.
		var found = existing([(Self.join(folder, name + ".php"), nil)])
		if !found.isEmpty { return found }
		// templates/Product/show.latte and templates/Product.show.latte
		var classic: [(directory: String, presenter: String, action: String?)] = []
		if Self.name(folder) == "templates" {
			let parts = name.split(separator: ".", maxSplits: 1).map(String.init)
			if parts.count == 2 { classic.append((Self.folder(folder), parts[0], parts[1])) }
		} else if Self.name(Self.folder(folder)) == "templates" {
			classic.append((Self.folder(Self.folder(folder)), Self.name(folder), action))
		}
		for (directory, presenter, action) in classic {
			let file = presenter + "Presenter.php"
			found += existing([directory, Self.join(directory, "Presenters"), Self.join(directory, "presenters"),
			                   Self.join(Self.folder(directory), "Presenters"), Self.join(Self.folder(directory), "presenters")]
				.map { ($0.flatMap { Self.join($0, file) }, action) })
			if found.isEmpty {
				// Nette looks beside the folder of the presenter, whatever its name is, unless there are templates in it.
				found = files.filter { $0.hasSuffix("/" + file) && Self.folder(Self.folder($0)) == directory }.sorted()
					.filter { path in !files.contains { $0.hasPrefix(Self.folder(path) + "/templates/") } }.map { ($0, action) }
			}
		}
		if !found.isEmpty { return found }
		// Product/show.latte next to Product/ProductPresenter.php
		let beside = files.filter { $0.hasSuffix("Presenter.php") && Self.folder($0) == folder }.sorted()
		return beside.count == 1 ? [(beside[0], action)] : []
	}

	/// The templates of a presenter or control file: of one action, or all of them.
	func templates(of path: String, action: String?) -> [String] {
		let folder = Self.folder(path), file = String(Self.name(path).dropLast(".php".count))
		let templates = files.filter { $0.hasSuffix(".latte") }
		guard file.hasSuffix("Presenter") else {
			return templates.filter { $0 == Self.join(folder, file + ".latte") }
		}
		return templates.filter { template in
			owners(of: template).contains { $0.path == path && (action == nil || $0.action == action) }
		}.sorted()
	}

	/// From a presenter to the templates of the method at `offset`, from a template to the
	/// presenter's methods of its action.
	func counterparts(at offset: Int, source: [UInt8], path: String) -> [Target] {
		guard path.hasSuffix(".latte") else {
			// The method whose name comes last before the end of the caret's line.
			let line = source[min(offset, source.count)...].firstIndex(of: UInt8(ascii: "\n")) ?? source.count
			let method = PHPSymbolCollector.symbols(in: PHPParser.parse(source)).flatMap(\.members)
				.last { $0.kind == .method && Int($0.nameRange.lowerBound) <= line }
			let action = method.flatMap { Self.action(of: $0.name) }
			let found = templates(of: path, action: action)
			return (found.isEmpty ? templates(of: path, action: nil) : found).map { Target($0) }
		}
		return owners(of: path).flatMap { owner -> [Target] in
			let types = types(in: owner.path)
			guard let action = owner.action else { return types.map { Target($0.path, Self.range($0.symbol)) } }
			return members(["action", "render"], action, of: types, otherwise: nil)
		}
	}

	/// `show` for `renderShow` and `actionShow`.
	static func action(of method: String) -> String? {
		for prefix in ["render", "action"] where method.hasPrefix(prefix) && method.count > prefix.count {
			let rest = method.dropFirst(prefix.count)
			return rest.prefix(1).lowercased() + rest.dropFirst()
		}
		return nil
	}

	/// What Nette calls a method for by its name.
	enum Role: Sendable {
		case action, signal, component

		var leads: [String] {
			switch self {
			case .action: ["render", "action"]
			case .signal: ["handle"]
			case .component: ["createComponent"]
			}
		}
	}

	/// `delete` with its role and what stands before it for `handleDelete`. Nil for other methods.
	static func called(by method: String) -> (name: String, role: Role, lead: String)? {
		for role in [Role.action, .signal, .component] {
			for lead in role.leads where method.hasPrefix(lead) && method.dropFirst(lead.count).first?.isUppercase == true {
				let rest = method.dropFirst(lead.count)
				return (rest.prefix(1).lowercased() + rest.dropFirst(), role, lead)
			}
		}
		return nil
	}

	// MARK: Text

	struct Word {
		/// Without quotes.
		let text: String
		/// The byte where `text` starts.
		let start: Int
		let quoted: Bool

		var range: Range<Int> { start..<start + text.utf8.count }
	}

	/// The words of tag arguments, up to the first comma.
	static func words(_ bytes: ArraySlice<UInt8>) -> [Word] {
		var words: [Word] = []
		var i = bytes.startIndex
		while i < bytes.endIndex, words.count < 4 {
			let byte = bytes[i]
			if byte == UInt8(ascii: ",") { break }
			if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
				i += 1
				continue
			}
			let quoted = byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'")
			if quoted { i += 1 }
			let start = i
			while i < bytes.endIndex, quoted ? bytes[i] != byte : !" \t\r\n,".utf8.contains(bytes[i]) { i += 1 }
			words.append(Word(text: String(decoding: bytes[start..<i], as: UTF8.self), start: start, quoted: quoted))
			if quoted && i < bytes.endIndex { i += 1 }
		}
		return words
	}

	static func folder(_ path: String) -> String {
		path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
	}

	static func name(_ path: String) -> String {
		path.lastIndex(of: "/").map { String(path[path.index(after: $0)...]) } ?? path
	}

	/// `relative` against `folder`, nil when it leads above the project.
	static func join(_ folder: String, _ relative: String) -> String? {
		var parts = folder.split(separator: "/")
		for part in relative.split(separator: "/") {
			if part == ".." {
				guard !parts.isEmpty else { return nil }
				parts.removeLast()
			} else if part != "." {
				parts.append(part)
			}
		}
		return parts.joined(separator: "/")
	}
}
