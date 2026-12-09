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

	private static let maxTemplates = 100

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
		var words = Self.words(source[tag.arguments])
		switch tag.name {
		case "link", "plink", "ifCurrent":
			return destination(words, from: path)
		case "layout", "extends", "import", "embed", "sandbox", "include":
			var isBlock = false
			if words.first?.text == "block", words.count > 1 {
				words.removeFirst()
				isBlock = true
			}
			guard let first = words.first, !first.text.hasPrefix("$") else { return [] }
			// `{include name from 'file.latte'}`
			if words.count > 2, words[1].text == "from" {
				guard let file = file(words[2].text, from: path) else { return [] }
				return offset >= words[2].start ? [Target(file)] : blocks(first.text, in: file, source: nil)
			}
			if tag.name == "include" || tag.name == "embed",
			   isBlock || first.text.hasPrefix("#") || !first.quoted && !first.text.contains(".") && !first.text.contains("/") {
				return blocks(first.text, in: path, source: source)
			}
			return file(first.text, from: path).map { [Target($0)] } ?? []
		default:
			return []
		}
	}

	/// The `{block}` or `{define}` called `name`: in the template, then in what it extends or
	/// imports, then in any template of the project.
	private func blocks(_ name: String, in path: String, source: [UInt8]?) -> [Target] {
		let name = String(name.drop { $0 == "#" })
		var queue = [path], seen: Set<String> = [path], next = 0
		while next < queue.count, next < Self.maxTemplates {
			let current = queue[next]
			next += 1
			guard let text = current == path ? source ?? read(current) : read(current) else { continue }
			let template = LatteTemplate(source: text)
			let found = Self.blocks(name, of: template, in: text).map { Target(current, $0) }
			if !found.isEmpty { return found }
			for tag in template.tags where ["layout", "extends", "import"].contains(tag.name) {
				guard let first = Self.words(text[tag.arguments]).first, let file = file(first.text, from: current),
				      seen.insert(file).inserted else { continue }
				queue.append(file)
			}
		}
		return files.filter { $0.hasSuffix(".latte") && !seen.contains($0) }.sorted().flatMap { file -> [Target] in
			guard let text = read(file), PHPUsages.contains(text, Array(name.utf8)) else { return [] }
			return Self.blocks(name, of: LatteTemplate(source: text), in: text).map { Target(file, $0) }
		}
	}

	private static func blocks(_ name: String, of template: LatteTemplate, in source: [UInt8]) -> [Range<Int>] {
		template.tags.compactMap { tag in
			guard !tag.closing, tag.name == "block" || tag.name == "define" else { return nil }
			var words = words(source[tag.arguments])
			if words.first?.text == "local" { words.removeFirst() }
			guard let first = words.first, first.text.drop(while: { $0 == "#" }) == name else { return nil }
			return first.start..<first.start + first.text.utf8.count
		}
	}

	/// A file as written in a template of `path`.
	private func file(_ written: String, from path: String) -> String? {
		let joined = Self.join(Self.folder(path), written)
		return joined.flatMap { files.contains($0) ? $0 : nil }
	}

	// MARK: Links

	/// `Module:Presenter:action`, `action`, `signal!` or `this`, relative to the template.
	private func destination(_ words: [Word], from path: String) -> [Target] {
		guard var text = words.first?.text else { return [] }
		if text.hasPrefix("//") { text.removeFirst(2) }
		text = String(text.prefix { $0 != "#" && $0 != "?" })
		// Variables, and links into components.
		guard !text.isEmpty, !text.contains("$"), !text.contains("-") else { return [] }
		let isSignal = text.hasSuffix("!")
		if isSignal { text.removeLast() }
		let absolute = text.hasPrefix(":")
		var parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
		if absolute { parts.removeFirst() }
		guard var action = parts.popLast() else { return [] }
		let owners = owners(of: path)
		if parts.isEmpty {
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
		let presenter = parts.removeLast()
		return presenters(named: presenter, modules: parts, from: path, absolute: absolute).flatMap { declaration in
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
	private func presenters(named name: String, modules: [String], from path: String,
	                        absolute: Bool) -> [PHPIndex.Declaration] {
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
		guard let word = words.first else { return nil }
		var text = word.text
		var start = word.start
		if text.hasPrefix("//") {
			text.removeFirst(2)
			start += 2
		}
		text = String(text.prefix { $0 != "#" && $0 != "?" })
		guard !text.isEmpty, !text.contains("$"), !text.contains("-"), !text.contains("{") else { return nil }
		let isSignal = text.hasSuffix("!")
		if isSignal { text.removeLast() }
		let absolute = text.hasPrefix(":")
		var parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
		if absolute { parts.removeFirst() }
		guard var action = parts.popLast() else { return nil }
		let range = start..<start + text.utf8.count + (isSignal ? 1 : 0)
		let prefixes = isSignal ? ["handle"] : ["action", "render"]
		if parts.isEmpty {
			guard !action.isEmpty, action != "this" else { return nil }
			// A layout belongs to every presenter, so its links are not judged.
			let owners = owners(of: path).filter { $0.action != nil || $0.path.hasSuffix("Control.php") }
			let declarations = owners.flatMap { types(in: $0.path) }
			// A control has signals only.
			guard !owners.isEmpty, !declarations.isEmpty,
			      isSignal || owners.allSatisfy({ $0.path.hasSuffix("Presenter.php") }) else { return nil }
			return exists(action, prefixes, in: declarations, signal: isSignal) ? nil
				: PHPInspection(kind: isSignal ? .unknownSignal : .unknownAction, name: text, range: range)
		}
		if action.isEmpty { action = "default" }
		let presenter = parts.removeLast()
		let found = presenters(named: presenter, modules: parts, from: path, absolute: absolute)
		guard !found.isEmpty else {
			return PHPInspection(kind: .unknownPresenter, name: (parts + [presenter]).joined(separator: ":"), range: range)
		}
		return exists(action, prefixes, in: found, signal: isSignal) ? nil
			: PHPInspection(kind: isSignal ? .unknownSignal : .unknownAction, name: text, range: range)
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
	private static func action(of method: String) -> String? {
		for prefix in ["render", "action"] where method.hasPrefix(prefix) && method.count > prefix.count {
			let rest = method.dropFirst(prefix.count)
			return rest.prefix(1).lowercased() + rest.dropFirst()
		}
		return nil
	}

	// MARK: Text

	private struct Word {
		/// Without quotes.
		let text: String
		/// The byte where `text` starts.
		let start: Int
		let quoted: Bool
	}

	/// The words of tag arguments, up to the first comma.
	private static func words(_ bytes: ArraySlice<UInt8>) -> [Word] {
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

	private static func folder(_ path: String) -> String {
		path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
	}

	private static func name(_ path: String) -> String {
		path.lastIndex(of: "/").map { String(path[path.index(after: $0)...]) } ?? path
	}

	/// `relative` against `folder`, nil when it leads above the project.
	private static func join(_ folder: String, _ relative: String) -> String? {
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
