/// The files and blocks that templates take from each other.
nonisolated struct LatteBlocks {
	/// What `{include}`, `{embed}`, `{layout}` and the like name, nil for what is not written out.
	struct Inclusion {
		var block: LatteNavigation.Word?
		var file: LatteNavigation.Word?
		/// The blocks of the file join those of the template.
		var sharesBlocks = false
		/// Neither `{layout none}` nor a name the template itself decides, but an expression.
		var isDynamic = false
	}

	/// The blocks a template makes and the files it shares blocks with.
	private struct Content {
		var blocks: [LatteNavigation.Word] = []
		var linked: Set<String> = []
		/// Whether every block and file is written out and found.
		var isComplete = true
	}

	private static let maxTemplates = 1000
	private static let inclusions: Set<String> = ["include", "embed", "sandbox", "layout", "extends", "import"]
	private static let makers: Set<String> = ["block", "define", "snippet"]
	/// Words with a meaning of their own where a block is named.
	static let reserved: Set<String> = ["parent", "this", "block", "file", "local", "from", "with", "none", "auto"]

	let navigation: LatteNavigation

	// MARK: Tags

	/// Nil for a tag that includes nothing.
	static func inclusion(_ tag: LatteTemplate.Tag, _ source: [UInt8]) -> Inclusion? {
		guard !tag.closing, inclusions.contains(tag.name) else { return nil }
		var words = LatteNavigation.words(source[tag.arguments]), kind = ""
		let takesBlocks = tag.name == "include" || tag.name == "embed"
		if takesBlocks, words.count > 1, !words[0].quoted, ["block", "file"].contains(words[0].text) { kind = words.removeFirst().text }
		var result = Inclusion(sharesBlocks: !takesBlocks && tag.name != "sandbox")
		guard let first = words.first else { return result }
		if !first.quoted, ["layout", "extends"].contains(tag.name), ["none", "auto"].contains(first.text) { return result }
		guard let name = literal(first, before: words.dropFirst().first) else {
			result.isDynamic = true
			return result
		}
		let isName = name.text.hasPrefix("#") || name.text.utf8.allSatisfy { PHPCompletion.isWord($0) || $0 == UInt8(ascii: "-") }
		guard takesBlocks, kind == "block" || kind.isEmpty && isName else {
			result.file = name
			result.sharesBlocks = result.sharesBlocks || tag.name == "embed" || words.dropFirst().first?.text == "with"
			return result
		}
		if !["parent", "this"].contains(name.text) { result.block = name.withoutHash }
		if words.count > 2, words[1].text == "from" {
			result.file = literal(words[2], before: nil)
			result.isDynamic = result.file == nil
		}
		return result
	}

	/// The word when it is a plain string, without what follows it at once.
	static func literal(_ word: LatteNavigation.Word, before next: LatteNavigation.Word?) -> LatteNavigation.Word? {
		var text = word.text
		if word.quoted {
			// An operator makes it a part of an expression.
			let after = next.flatMap { $0.quoted ? nil : Array($0.text.utf8.prefix(2)) } ?? []
			if let first = after.first, !(PHPCompletion.isWord(first) || first == UInt8(ascii: "$") || first == UInt8(ascii: "|") && after.last != first) { return nil }
			guard !text.isEmpty, !text.contains(where: { "$\\{".contains($0) }) else { return nil }
		} else {
			text = String(text.prefix { $0 != "|" })
			guard !text.isEmpty, Int(text) == nil, !text.contains("::"),
			      text.utf8.allSatisfy({ PHPCompletion.isWord($0) && $0 < 0x80 || "./@#!:-".utf8.contains($0) }) else { return nil }
		}
		return LatteNavigation.Word(text: text, start: word.start, quoted: word.quoted)
	}

	/// The blocks a condition asks for: `{ifset name}`, `{ifset block name}` and `hasBlock('name')`.
	static func asked(in source: [UInt8], _ range: Range<Int>, isSet: Bool) -> [LatteNavigation.Word] {
		var result: [LatteNavigation.Word] = []
		if isSet {
			for part in source[range].split(separator: UInt8(ascii: ",")) {
				var words = LatteNavigation.words(part)
				if words.count == 2, words[0].text == "block" { words.removeFirst() }
				if words.count == 1, let name = literal(words[0], before: nil), !name.text.contains(where: { "./:".contains($0) }) { result.append(name.withoutHash) }
			}
		}
		var rest = source[range]
		while let call = rest.firstRange(of: Array("hasBlock(".utf8)) {
			rest = rest[call.upperBound...]
			let inner = rest.prefix { $0 != UInt8(ascii: ")") }
			if let word = LatteNavigation.words(inner).first, let name = literal(word, before: nil) { result.append(name) }
		}
		return result
	}

	/// The names of `{block}`, `{define}`, `{snippet}` and their attributes, nil when one is not written out.
	private static func blocks(of template: LatteTemplate, _ source: [UInt8]) -> [LatteNavigation.Word]? {
		var places = template.tags.filter { !$0.closing && makers.contains($0.name) }.map { ($0.name, $0.arguments) }
		for attribute in template.attributes {
			let name = attribute.name.split(separator: "-").last.map(String.init) ?? ""
			if makers.contains(name) { places.append((name, attribute.value)) }
		}
		var result: [LatteNavigation.Word] = []
		for (kind, range) in places {
			var words = LatteNavigation.words(source[range])
			if words.count > 1, !words[0].quoted, words[0].text == "local" { words.removeFirst() }
			// One without a name.
			guard let first = words.first, !first.text.hasPrefix("|") else { continue }
			if let name = literal(first, before: words.dropFirst().first) {
				result.append(name.withoutHash)
			} else if kind != "snippet" {
				return nil
			}
		}
		return result
	}

	private func content(of path: String, _ source: [UInt8]) -> Content {
		let template = LatteTemplate(source: source)
		var result = Content()
		if let blocks = Self.blocks(of: template, source) { result.blocks = blocks } else { result.isComplete = false }
		for case let inclusion? in template.tags.map({ Self.inclusion($0, source) }) where inclusion.sharesBlocks {
			if let file = inclusion.file.flatMap({ navigation.file($0.text, from: path) }) {
				result.linked.insert(file)
			} else if inclusion.isDynamic || inclusion.file != nil {
				result.isComplete = false
			}
		}
		return result
	}

	private var templates: [String] { navigation.files.filter { $0.hasSuffix(".latte") }.sorted() }

	// MARK: Questions

	/// Where the block is made: in the template, then in what it shares blocks with, then in any template of the project.
	func definitions(of name: String, in path: String, source: [UInt8]?) -> [LatteNavigation.Target] {
		var queue = [path], seen: Set<String> = [path], next = 0
		func targets(_ content: Content, _ file: String) -> [LatteNavigation.Target] { content.blocks.filter { $0.text == name }.map { .init(file, $0.range) } }
		while next < queue.count, next < Self.maxTemplates {
			let current = queue[next]
			next += 1
			guard let text = current == path ? source ?? navigation.read(current) : navigation.read(current) else { continue }
			let made = content(of: current, text), found = targets(made, current)
			if !found.isEmpty { return found }
			queue += made.linked.sorted().filter { seen.insert($0).inserted }
		}
		return templates.filter { !seen.contains($0) }.flatMap { file -> [LatteNavigation.Target] in
			guard let text = navigation.read(file), PHPUsages.contains(text, Array(name.utf8)) else { return [] }
			return targets(content(of: file, text), file)
		}
	}

	/// The blocks a template can include. Nil when some of them may not be known.
	private func reachable(from path: String, source: [UInt8]) -> Set<String>? {
		let all = templates
		guard all.count <= Self.maxTemplates else { return nil }
		// The layout may be chosen by the presenter.
		var queue = [path] + all.filter { LatteNavigation.name($0).hasPrefix("@") && $0 != path }
		let file = Array(LatteNavigation.name(path).utf8)
		// Who uses it as a layout or takes its blocks gives it its own: those are not followed one by one.
		if LatteNavigation.name(path).hasPrefix("@") || all.contains(where: { other in
			guard other != path, let text = navigation.read(other), PHPUsages.contains(text, file) else { return false }
			return content(of: other, text).linked.contains(path)
		}) { queue = [path] + all.filter { $0 != path } }
		var seen = Set(queue), names: Set<String> = [], next = 0
		while next < queue.count {
			let current = queue[next]
			next += 1
			guard let text = current == path ? source : navigation.read(current) else { return nil }
			let made = content(of: current, text)
			guard made.isComplete else { return nil }
			names.formUnion(made.blocks.map(\.text))
			queue += made.linked.sorted().filter { seen.insert($0).inserted }
		}
		return names
	}

	/// Files that do not exist and blocks that nothing makes. `exists` tells of files that the project does not list.
	func problems(source: [UInt8], path: String, exists: (String) -> Bool) -> [PHPInspection] {
		let template = LatteTemplate(source: source)
		var result: [PHPInspection] = []
		let asks = ["file_exists", "is_file"].contains { PHPUsages.contains(source, Array($0.utf8)) }
		let embedded = template.ranges(of: "embed", end: source.count)
		var known: [String: Set<String>?] = [:]
		func blocks(_ file: String, _ text: [UInt8]) -> Set<String>? {
			if let found = known[file] { return found }
			let found = reachable(from: file, source: text)
			known[file] = .some(found)
			return found
		}
		for tag in template.tags {
			guard let inclusion = Self.inclusion(tag, source) else { continue }
			var target = (path: path, source: source)
			if let file = inclusion.file {
				guard let found = navigation.file(file.text, from: path) else {
					if !asks, let missing = navigation.place(of: file.text, from: path), !exists(missing) {
						result.append(PHPInspection(kind: .unknownTemplate, name: file.text, range: file.range))
					}
					continue
				}
				guard inclusion.block != nil, let text = navigation.read(found) else { continue }
				target = (found, text)
			}
			// Inside of `{embed}` the blocks are those of the embedded file.
			guard let block = inclusion.block, !inclusion.isDynamic, !embedded.contains(where: { $0.contains(tag.range.lowerBound) }),
			      !Self.asks(for: block.text, template, source), let names = blocks(target.path, target.source), !names.contains(block.text) else { continue }
			result.append(PHPInspection(kind: .unknownBlock, name: block.text, range: block.range))
		}
		return result
	}

	/// Whether a condition asks for the block first, by `{ifset name}` or `hasBlock()`.
	private static func asks(for name: String, _ template: LatteTemplate, _ source: [UInt8]) -> Bool {
		let conditions: Set<String> = ["if", "ifset", "elseif", "elseifset"]
		let places = template.tags.filter { conditions.contains($0.name) }.map(\.arguments)
			+ template.attributes.filter { $0.name.split(separator: "-").last.map { conditions.contains(String($0)) } == true }.map(\.value)
		return places.contains { PHPUsages.contains(Array(source[$0]), Array(name.utf8)) }
	}

	// MARK: Completion

	/// Whether the line up to the caret ends in a quoted name of a file or block: `{include '../ro`.
	static func isInFileName(_ line: [UInt8]) -> Bool {
		var end = line.count
		while end > 0, PHPCompletion.isWord(line[end - 1]) || "./@#-".utf8.contains(line[end - 1]) { end -= 1 }
		guard end > 1, line[end - 1] == UInt8(ascii: "'") || line[end - 1] == UInt8(ascii: "\""), line[end - 2].isASCIISpace,
		      let open = line[..<end].lastIndex(of: UInt8(ascii: "{")) else { return false }
		let words = String(decoding: line[(open + 1)..<(end - 1)], as: UTF8.self).split(whereSeparator: \.isWhitespace)
		return words.first.map { inclusions.contains(String($0)) } == true && (words.count == 1 || ["file", "block", "from"].contains(words.last))
	}

	/// The blocks and files that may be written at the place, nil when nothing is included there.
	func proposals(at offset: Int, source: [UInt8], path: String) -> PHPProposals? {
		guard offset >= 0, offset <= source.count else { return nil }
		var start = offset
		while start > 0, PHPCompletion.isWord(source[start - 1]) || "./@#-".utf8.contains(source[start - 1]) { start -= 1 }
		var end = start
		let quoted = end > 0 && (source[end - 1] == UInt8(ascii: "'") || source[end - 1] == UInt8(ascii: "\""))
		if quoted { end -= 1 }
		guard let open = source[..<end].lastIndex(where: { $0 == UInt8(ascii: "{") || $0 == UInt8(ascii: "}") }), source[open] == UInt8(ascii: "{") else { return nil }
		let words = String(decoding: source[(open + 1)..<end], as: UTF8.self).split(whereSeparator: \.isWhitespace).map(String.init)
		guard let tag = words.first, Self.inclusions.contains(tag), source[end - 1].isASCIISpace else { return nil }
		let takesBlocks = tag == "include" || tag == "embed", isFrom = takesBlocks && words.last == "from"
		guard words.count == 1 || isFrom || takesBlocks && words.count == 2 && ["block", "file"].contains(words[1]) else { return nil }
		// Only the last word is replaced.
		var typed = String(decoding: source[start..<offset], as: UTF8.self), word = typed.endIndex
		while word > typed.startIndex, typed[..<word].utf8.last.map(PHPCompletion.isWord) == true { word = typed.index(before: word) }
		typed = String(typed[..<word])
		var result = PHPProposals()
		func add(_ name: String, _ detail: String?, _ kind: PHPProposal.Kind, _ text: String? = nil) {
			guard name.hasPrefix(typed) else { return }
			let rest = String(name.dropFirst(typed.count))
			result.items.append(PHPProposal(label: name, kind: kind, detail: detail, filterText: rest, insertText: text ?? rest))
		}
		if takesBlocks, !isFrom, words.last != "file" {
			if typed.hasPrefix("#") { typed.removeFirst() }
			var seen: Set<String> = []
			let layouts = templates.filter { LatteNavigation.name($0).hasPrefix("@") && $0 != path }
			var queue = [path] + layouts, next = 0, files = Set(queue)
			while next < queue.count, next < Self.maxTemplates {
				let current = queue[next]
				next += 1
				guard let text = current == path ? source : navigation.read(current) else { continue }
				let made = content(of: current, text)
				for block in made.blocks where seen.insert(block.text).inserted { add(block.text, LatteNavigation.name(current), .method) }
				queue += made.linked.sorted().filter { files.insert($0).inserted }
			}
		}
		if words.last != "block" {
			let folder = LatteNavigation.folder(path)
			for file in templates where file != path {
				let name = Self.relative(file, to: folder)
				add(name, nil, .property, quoted || !typed.isEmpty ? nil : "'\(name)'")
			}
		}
		return result
	}

	/// `../Shared/row.latte`
	private static func relative(_ path: String, to folder: String) -> String {
		let parts = path.split(separator: "/"), from = folder.split(separator: "/")
		let shared = zip(parts.dropLast(), from).prefix { $0 == $1 }.count
		return (Array(repeating: "..", count: from.count - shared) + parts[shared...]).joined(separator: "/")
	}
}

nonisolated extension LatteNavigation.Word {
	var withoutHash: Self { text.hasPrefix("#") ? Self(text: String(text.dropFirst()), start: start + 1, quoted: quoted) : self }
}
