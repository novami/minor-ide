import Foundation

/// The components of presenters and controls by their names: `createComponentGrid()` with `{control grid}`, `{form …}`,
/// `$this['grid']` and links as `grid-delete!`.
nonisolated extension LatteActions {
	private static let makers: Set<String> = ["control", "form", "formContext"]
	private static let getting: Set<String> = ["getComponent", "removeComponent"]
	private static let maxDepth = 6

	/// One name of `grid-paginator` with the ones it is reached through.
	private struct Segment {
		let name: String
		let range: Range<Int>
		let before: [String]
	}

	// MARK: Classes

	/// The files of the class that `grid-paginator` of the presenter or control makes, empty when it is not of the project. Nil when it is not known.
	func classes(ofComponent path: [String], from file: String) -> Set<String>? {
		var files: Set<String> = [file]
		guard path.count <= Self.maxDepth else { return nil }
		for name in path {
			var next: Set<String> = []
			for file in files {
				guard let made = classes(ofComponent: name, in: file) else { return nil }
				next.formUnion(made)
			}
			files = next
		}
		return files
	}

	private func classes(ofComponent name: String, in file: String) -> Set<String>? {
		guard let factory = members(of: file, name, .component).first, var finder = owners.finder(factory.path),
		      let method = (finder.parsed[factory.path] ?? []).flatMap(\.members).first(where: { Int($0.nameRange.lowerBound) == factory.range.lowerBound }) else { return nil }
		var names = method.type.classes
		if names.isEmpty, let node = finder.node(named: method.nameRange.lowerBound), let body = finder.tree.child(node, .block) {
			for node in finder.nodes(below: body) where finder.tree.nodes[node].kind == .returnStatement {
				if let value = finder.tree.children(of: node).first { names += finder.type(at: value).classes }
			}
		}
		guard !names.isEmpty else { return nil }
		var result: Set<String> = []
		for name in names {
			let found = navigation.index.declarations(of: name, in: .type)
			// One that nobody declares may be anything.
			guard !found.isEmpty else { return LatteOwners.isNette(name) ? result : nil }
			result.formUnion(found.map(\.path).filter(navigation.files.contains))
		}
		return result
	}

	// MARK: What is asked about

	/// The component named at the place, not by its method.
	func component(at offset: Int, source: [UInt8], path: String) -> (name: String, targets: [Target])? {
		func made(_ segments: [Segment], from files: [String]) -> (name: String, targets: [Target])? {
			guard let segment = segments.first(where: { $0.range.lowerBound <= offset && offset <= $0.range.upperBound }) else { return nil }
			let owners = files.flatMap { classes(ofComponent: segment.before, from: $0) ?? [] }
			return owners.lazy.map { members(of: $0, segment.name, .component) }.first { !$0.isEmpty }.map { (segment.name, $0) }
		}
		if path.hasSuffix(".latte") {
			let words = Self.names(in: LatteTemplate(source: source), source)
			return words.lazy.compactMap { made($0, from: owners.owners(of: path).owners.map(\.path)) }.first
		}
		guard path.hasSuffix(".php"), let finder = owners.finder(path) else { return nil }
		return Self.uses(in: finder).lazy.filter { $0.receiver == "$this" }.compactMap { made($0.segments, from: [path]) }.first
	}

	// MARK: Places

	func readComponent(_ action: Action, into result: inout LatteRename) {
		for path in navigation.files.sorted() {
			guard let source = navigation.read(path), mayName(source, action) else { continue }
			if path.hasSuffix(".latte"), let template = owners.template(path)?.template {
				let found = owners.owners(of: path), files = found.owners.map(\.path)
				for segments in Self.names(in: template, source) {
					for segment in segments where segment.name == action.name {
						if let match = match(segment, from: files, isShared: found.isShared, action) { add(segment.range, in: path, match, into: &result) }
					}
				}
				readAccess(source, path, files, action, into: &result)
			} else if path.hasSuffix(".php"), let finder = owners.finder(path) {
				for use in Self.uses(in: finder) {
					for segment in use.segments where segment.name == action.name {
						if use.receiver == "$this", !action.code.contains(path) || action.presenters.contains(path) || !segment.before.isEmpty {
							if let match = match(segment, from: [path], isShared: false, action) { add(segment.range, in: path, match, into: &result) }
						} else if use.receiver == "$this" || ["resenter", "ontrol", "arent"].contains(where: use.receiver.contains) {
							result.add(possible: segment.range, in: path, .elsewhere)
						}
					}
				}
			}
			readPage(source, path, action, into: &result)
		}
		for path in pages.files { if let source = pages.read(path) { readPage(source, path, action, into: &result) } }
	}

	private func match(_ segment: Segment, from files: [String], isShared: Bool, _ action: Action) -> Match? {
		let found = files.map { classes(ofComponent: segment.before, from: $0) }
		let hits = found.filter { $0?.isDisjoint(with: action.presenters) == false }.count, isKnown = !found.contains { $0 == nil }
		if hits == 0 { return isKnown ? nil : .some }
		return hits == files.count && !isShared ? .all : .some
	}

	/// The names in `{control grid:render}`, `{form name}`, `<form n:name=…>` and links to signals of components.
	private static func names(in template: LatteTemplate, _ source: [UInt8]) -> [[Segment]] {
		var result: [[Segment]] = []
		for tag in template.tags where !tag.closing && makers.contains(tag.name) {
			if let word = LatteNavigation.words(source[tag.arguments]).first { result.append(segments(of: word)) }
		}
		for attribute in template.attributes where attribute.name == "name" && LatteForms.element(before: attribute.value.lowerBound, in: source).name == "form" {
			if let word = LatteNavigation.words(source[attribute.value]).first { result.append(segments(of: word)) }
		}
		for word in links(in: template, source) where word.text.contains("-") { result.append(segments(of: word, isLink: true)) }
		return result
	}

	/// In a link the last one is the signal.
	private static func segments(of word: LatteNavigation.Word, isLink: Bool = false) -> [Segment] {
		let text = word.text.prefix { !"#?:!".contains($0) }
		if isLink, !word.text.dropFirst(text.count).hasPrefix("!") { return [] }
		var result: [Segment] = [], start = word.start
		let parts = text.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
		for part in isLink ? parts.dropLast() : parts[...] {
			guard PHPRename.isIdentifier(part) else { break }
			result.append(Segment(name: part, range: start..<start + part.utf8.count, before: result.map(\.name)))
			start += part.utf8.count + 1
		}
		return result
	}

	/// `$this['grid-paginator']`, `$this->getComponent('grid')` and links of PHP.
	private static func uses(in finder: PHPDefinition) -> [(receiver: String, segments: [Segment])] {
		let tree = finder.tree
		func segments(_ literal: Int, isLink: Bool = false) -> [Segment] {
			finder.key(literal).map { Self.segments(of: .init(text: $0, start: Int(finder.place(of: $0, at: literal).lowerBound), quoted: true), isLink: isLink) } ?? []
		}
		var result: [(receiver: String, segments: [Segment])] = []
		for node in tree.nodes.indices {
			let kind = tree.nodes[node].kind
			guard kind == .arrayAccess || kind == .methodCall else { continue }
			let parts = tree.children(of: node)
			guard parts.count > 1 else { continue }
			if kind == .arrayAccess {
				if tree.nodes[parts[1]].kind == .literal { result.append((tree.text(of: parts[0]), segments(parts[1]))) }
			} else if let name = finder.memberName(of: node)?.text, getting.contains(name), let value = finder.values(of: node).first {
				result.append((tree.text(of: parts[0]), segments(value)))
			}
		}
		for call in calls(in: finder) { for literal in call.literals { result.append((call.receiver, segments(literal, isLink: true))) } }
		return result.filter { !$0.segments.isEmpty }
	}

	/// `$control['grid']` and `$presenter['grid']` in the expressions of a template.
	private func readAccess(_ source: [UInt8], _ path: String, _ files: [String], _ action: Action, into result: inout LatteRename) {
		for (receiver, isControl) in [("$control", true), ("$presenter", false), ("$this", false)] {
			for place in LattePages.places(of: Array((receiver + "[").utf8), in: source) {
				let inner = source[place.upperBound...].prefix { $0 != UInt8(ascii: "]") }
				guard let word = LatteNavigation.words(inner).first, word.quoted else { continue }
				for segment in Self.segments(of: word) where segment.name == action.name {
					let found = match(segment, from: files, isShared: !isControl, action)
					if let found { add(segment.range, in: path, found, into: &result) } else if !isControl { result.add(possible: segment.range, in: path, .elsewhere) }
				}
			}
		}
	}

	/// `snippet-grid-list`, `frm-registerForm-email` and `do=grid-delete`.
	private func readPage(_ source: [UInt8], _ path: String, _ action: Action, into result: inout LatteRename) {
		func isName(_ byte: UInt8) -> Bool { PHPCompletion.isWord(byte) || byte == UInt8(ascii: "-") }
		let name = Array(action.name.utf8), leads: [(text: String, reason: PossiblePlace.Reason, needsMore: Bool)] = [("snippet-", .snippet, true), ("frm-", .form, false), ("do=", .address, true)]
		for lead in leads {
			for place in LattePages.places(of: Array(lead.text.utf8), in: source) where place.lowerBound == 0 || !isName(source[place.lowerBound - 1]) {
				let end = source[place.upperBound...].firstIndex { !isName($0) } ?? source.count
				var start = place.upperBound
				for part in source[place.upperBound..<end].split(separator: UInt8(ascii: "-"), omittingEmptySubsequences: false) {
					let range = start..<start + part.count
					start += part.count + 1
					// The last one is the snippet or signal itself. The name of a field comes after its form.
					if part == name[...], !lead.needsMore || range.upperBound < end, LattePages.isWritten(place, in: source) {
						result.add(possible: range, in: path, lead.reason)
						break
					}
				}
			}
		}
	}
}
